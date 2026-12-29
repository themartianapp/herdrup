import Foundation

/// What an agent is doing, as the client is willing to act on it.
///
/// herdr serialises its own `AgentStatus` as `idle | working | blocked | done |
/// unknown`, and the field is optional. That gives the client THREE distinct
/// ways of not knowing, and the whole value of this type is refusing to merge
/// them:
///
///   - `.absent`      the field was not sent. `agent.list` only ever returns
///                    agent terminals, so this means an older server or a gap
///                    — NOT "this is not an agent".
///   - `.indefinite`  the server sent `"unknown"`. It looked and could not tell.
///   - `.unrecognised` the server sent something this client has never heard of.
///
/// The third is the one that matters. A future herdr adding, say,
/// `"waiting_approval"` would — under a `default: .idle` mapping — sort an agent
/// that is blocked on a human into the quietest group on the screen, and nothing
/// would ever report it. The bug would be invisible, permanent, and would look
/// exactly like the feature working.
///
/// So the raw string is CARRIED, not discarded. It costs one associated value
/// and it is the difference between a client that degrades and one that lies.
public enum AgentStatus: Equatable, Sendable {
    case idle
    case working
    case blocked
    case done
    /// The server sent `"unknown"` — it looked and could not determine a state.
    case indefinite
    /// A value this build does not know. The payload is retained verbatim so it
    /// can be surfaced and diagnosed rather than guessed at.
    case unrecognised(String)
    /// No `agent_status` field at all.
    case absent

    /// Maps the wire value. Deliberately has no `default:` collapsing arm — an
    /// unmatched string becomes `.unrecognised(raw)`, never a real state.
    public init(wire: String?) {
        guard let wire else { self = .absent; return }
        switch wire {
        case "idle": self = .idle
        case "working": self = .working
        case "blocked": self = .blocked
        case "done": self = .done
        case "unknown": self = .indefinite
        default: self = .unrecognised(wire)
        }
    }

    /// True only when herdr positively reports the agent is waiting on a human.
    ///
    /// NOT true for the unknown cases. Claiming an agent needs you when you do
    /// not know is a different lie from claiming it does not — this property
    /// answers exactly one question and the grouping below handles the rest.
    public var isBlocked: Bool { self == .blocked }
}

/// Which section of the list an agent belongs to.
///
/// Order is the screen's entire argument: the list exists to answer "does
/// anything need me?", so the answer sorts first and everything quiet sorts
/// last. `RawValue` is the sort key.
public enum AgentGroup: Int, Equatable, Sendable, CaseIterable, Comparable {
    /// herdr says this agent is waiting on a human.
    case needsYou = 0
    /// The pane is gone or the process exited.
    case stopped = 1
    /// THE FAIL-CLOSED PLACEMENT, and the reason this type exists.
    ///
    /// A status this build cannot interpret sorts ABOVE working and idle, not
    /// below them. "I do not know what this agent is doing" is nearer to *needs
    /// attention* than to *nothing to do*, and burying it is what would make a
    /// new upstream state permanently unobservable. Being wrong here is cheap —
    /// a stale row shown too prominently. Being wrong the other way is silent.
    case unrecognised = 2
    case working = 3
    case idle = 4

    public static func < (a: AgentGroup, b: AgentGroup) -> Bool {
        a.rawValue < b.rawValue
    }

    public var label: String {
        switch self {
        case .needsYou: return "needs you"
        case .stopped: return "stopped"
        case .unrecognised: return "unrecognised"
        case .working: return "working"
        case .idle: return "idle"
        }
    }

    /// Whether the section starts collapsed. Only the quiet tail does — a
    /// collapsed group must never be able to hide something wanting attention,
    /// which is why `.unrecognised` is not in here.
    public var startsCollapsed: Bool { self == .idle }
}

/// One row of the list, and the grouping decision for it.
public struct AgentRow: Equatable, Sendable, Identifiable {
    public let info: AgentInfo
    public let status: AgentStatus
    public let group: AgentGroup

    public var id: String { info.id }
    public var title: String { info.displayName }

    /// Whether the pane still exists. A row for a pane herdr no longer lists is
    /// `stopped` regardless of the last status it reported.
    public let isLive: Bool

    public init(info: AgentInfo, isLive: Bool = true) {
        self.info = info
        self.isLive = isLive
        let status = AgentStatus(wire: info.agentStatus)
        self.status = status
        self.group = AgentRow.resolvedGroup(info: info, status: status, isLive: isLive)
    }

    /// WHETHER THIS ROW'S STATE IS UNCONFIRMED. A FACT about the row, with no rendering
    /// opinion in it: the row is live and sits on a peer the home did not confirm on its
    /// last poll, whether that peer is merely degraded or fully unreachable.
    ///
    /// SEPARATE FROM `showsUnconfirmedMarker` ON PURPOSE, and the separation is the fix for
    /// a real defect: the count below used to reuse the marker, which excludes
    /// `isUnreachable` for a RENDERING reason, so a fully OFFLINE peer's last-known-blocked
    /// agents escalated into needs-you and were then reported as CONFIRMED on the two
    /// surfaces that have no row to mark. A predicate scoped to one surface's drawing
    /// decision is the wrong thing to count with.
    public var hasUnconfirmedState: Bool {
        isLive && info.hasUnconfirmedStatus
    }

    /// Whether this row should be DRAWN with a staleness marker. The fact above, minus the
    /// unreachable case, which already replaces the status outright with an offline mark;
    /// doubling up would say the same thing twice in one row.
    ///
    /// ONE DEFINITION, DELIBERATELY. Every surface that draws a status reads THIS rather
    /// than re-deriving it: the first version of this marker existed only on the roster
    /// card, which is how the lock screen went on asserting an unconfirmed count as fact.
    public var showsUnconfirmedMarker: Bool {
        hasUnconfirmedState && !info.isUnreachable
    }

    /// ESCALATION-ONLY overlay on `group(for:isLive:)`. Two signals may move a row UP
    /// into `needsYou`; nothing here may ever move a row toward a QUIETER section, so
    /// the fail-closed placement the group order encodes cannot be undone by a lenient
    /// field.
    ///
    /// TWO SITES, NOT ONE. `group(for:isLive:)` keeps its exhaustive switch, so adding an
    /// `AgentStatus` case still fails to compile THERE. This overlay does NOT get that
    /// protection: it compares by equality (`status == .indefinite`), which keeps
    /// compiling forever, so a new status would silently decline the last-known
    /// escalation. Anyone adding a case must visit both.
    ///
    /// 1. `inputPending`. The group switch reads ONLY the status string, so an agent
    ///    showing a plan-approval or AskUserQuestion menu while its status is anything
    ///    other than the literal "blocked" could never reach `needsYou`. The predicate
    ///    already exists as `AgentInfo.isAwaitingMenuInput` and already gates input
    ///    routing; this makes the LIST agree with the router instead of contradicting it.
    ///
    /// 2. `lastKnownStatus`, and ONLY when it reads `blocked`. A federated peer that
    ///    misses a SINGLE poll is marked Degraded, and the daemon then overwrites
    ///    `agent_status` with "unknown" and moves the real state into
    ///    `last_known_status`, so every agent on that machine leaves both `working` and
    ///    `needsYou` at once. Reading the surviving copy for the blocked case only keeps
    ///    a fleet agent that is waiting on a human visible, without presenting any other
    ///    stale state as though it were live. A last-known `working` deliberately does
    ///    NOT restore the `working` group: that would be a demotion out of
    ///    `unrecognised`, and "this machine went quiet on us" is the louder, truer thing
    ///    to say. The real remedy for that case is daemon-side, not blanking a whole
    ///    peer on one missed poll.
    static func resolvedGroup(info: AgentInfo, status: AgentStatus, isLive: Bool) -> AgentGroup {
        let base = group(for: status, isLive: isLive)
        // A pane that is gone needs nothing from anybody: never escalate off `.stopped`.
        guard isLive else { return base }
        if info.isAwaitingMenuInput { return .needsYou }
        // The `.indefinite` precondition is load-bearing, not decoration: a LIVE status is
        // authoritative, and `last_known_status` is only meaningful once the daemon has
        // blanked the live one to "unknown". Escalating on a known-idle row that happens to
        // carry a stale blocked value would resurrect a state the server already replaced.
        if status == .indefinite, AgentStatus(wire: info.lastKnownStatus).isBlocked {
            return .needsYou
        }
        return base
    }

    /// EXHAUSTIVE OVER `AgentStatus` ON PURPOSE — no `default:` arm.
    ///
    /// Adding a case to `AgentStatus` must fail to compile here rather than fall
    /// through to a guess. That compile error is the guard; a `default:` would
    /// silently swallow exactly the class of change this whole file exists to
    /// catch.
    static func group(for status: AgentStatus, isLive: Bool) -> AgentGroup {
        guard isLive else { return .stopped }
        switch status {
        case .blocked: return .needsYou
        case .working: return .working
        case .idle, .done: return .idle
        // Both of these mean "this build cannot say what is happening", and
        // both surface rather than sink. They stay SEPARATE cases in the status
        // type so a diagnostic can tell "the server could not tell" from "this
        // client is out of date", which are different problems with different
        // fixes — but they group identically, because the user's situation is
        // the same either way.
        // ALL THREE NOT-KNOWINGS SURFACE. `.absent` was grouped as `.idle`
        // here, on the reasoning that a missing status means "not an agent
        // pane". That reasoning was wrong, and the reviewer checked the server
        // rather than argue it: `agent_info` returns None unless
        // `terminal.is_agent_terminal()` (herdr src/app/agents.rs:368), so
        // every row in `agent.list` IS an agent. An absent status means an
        // older server or a gap — never a non-agent — and calling it definite
        // idle collapsed the exact case this file exists to surface.
        case .indefinite, .unrecognised, .absent: return .unrecognised
        }
    }
}

/// The whole list screen's state, derived from one `agent.list` response.
public struct AgentList: Equatable, Sendable {
    public let rows: [AgentRow]

    /// Sections in fixed group order, each holding its rows. Empty groups are
    /// omitted; the screen renders no heading for a section with nothing in it.
    public let sections: [(group: AgentGroup, rows: [AgentRow])]

    /// Archived agents (issue #173), kept OUT of the live status sections and out
    /// of `rows`/`needsYouCount`/`isQuiet` entirely — an archived agent needs
    /// nothing from you. Rendered in the screen's own collapsed "Archived" section,
    /// most-recently-archived first.
    public let archived: [AgentRow]

    /// Whether the only agent is idle. The idle group is shown open then: behind a closed
    /// "Idle 1" row a person who has just connected would see no agent at all.
    public var isOneIdleAgent: Bool {
        rows.count == 1 && rows[0].group == .idle
    }

    /// What the top of the screen says. Counts the `needsYou` GROUP, not the retained
    /// status. Reading `status.isBlocked` directly meant a blocked agent whose pane had
    /// since vanished sorted into `.stopped` and made `isQuiet` true while still
    /// reporting 1 here — the screen simultaneously claiming all-clear and one-waiting.
    ///
    /// THIS IS NO LONGER "positively-blocked agents only", and the older wording said so.
    /// `AgentRow.resolvedGroup` escalates two further shapes into the group: a row whose
    /// status is not `blocked` but which reports `input_pending`, and a row on a degraded
    /// peer whose blocked state is a LAST-KNOWN value. The second is a maybe by
    /// construction. That is a deliberate trade, because an agent waiting on a human is
    /// worse to hide than to over-report, and the row itself carries a staleness mark so
    /// the count is never the only thing the reader sees. An unrecognised status still has
    /// its own section and is still not counted here.
    public var needsYouCount: Int { rows.filter { $0.group == .needsYou }.count }

    /// How many of `needsYouCount` rest on a state the home could not confirm. A surface
    /// with no room for a per-row marker (the Live Activity) needs this to avoid asserting
    /// an unconfirmed "N need you" as fact on the lock screen.
    public var unconfirmedNeedsYouCount: Int {
        // `hasUnconfirmedState`, NOT `showsUnconfirmedMarker`. The marker excludes
        // unreachable rows because the card draws them an offline badge instead, and
        // counting with that exclusion reported a fully OFFLINE peer's stale guess as
        // CONFIRMED on exactly the two surfaces that have no row to mark.
        rows.filter { $0.group == .needsYou && $0.hasUnconfirmedState }.count
    }

    /// THE ACTIVITY HEADLINE, which answers a DIFFERENT QUESTION FROM THE LIST ORDER, and
    /// lives here rather than in the app so it can be tested at all.
    ///
    /// `AgentGroup`'s ordering is a LIST order: it answers "which section does this row
    /// belong in, and what does the reader most need to scroll to". A gone pane sorts high
    /// there on purpose. The Live Activity asks something else — "what is this session
    /// doing right now" — and reusing the list order to answer it made a single freshly
    /// stopped pane outrank N working agents, so the lock screen showed a red Stopped dot
    /// above a summary line reading "N working": one surface contradicting itself.
    ///
    /// This is the FOURTH time in this PR's review history that a predicate scoped for one
    /// surface was reused to answer another surface's question, so the rule is written once,
    /// here, next to the ordering it deliberately differs from.
    ///
    /// The rule, in order:
    ///  1. `needsYou`, and WITHIN it a CONFIRMED row before an unconfirmed one, so the
    ///     headline names an agent we actually know is waiting rather than a last-known
    ///     guess on a peer that went quiet. The doubt is still reported, by
    ///     `unconfirmedNeedsYouCount`; what changes is that it no longer picks the NAME.
    ///  2. `unrecognised`, keeping the fail-closed placement: not knowing what an agent is
    ///     doing is nearer to needing attention than to nothing to do.
    ///  3. `working`, then `idle`.
    ///  4. `stopped` LAST. A pane that is gone is not what the session is doing, so it is
    ///     the headline only when there is nothing else to say — which is honest, because
    ///     then it is the whole truth.
    public var activityLead: AgentRow? {
        func rank(_ r: AgentRow) -> Int {
            switch r.group {
            case .needsYou:     return r.hasUnconfirmedState ? 1 : 0
            case .unrecognised: return 2
            case .working:      return 3
            case .idle:         return 4
            case .stopped:      return 5
            }
        }
        // WHICH ROW WINS A TIE, corrected twice over — the previous comment here made two claims
        // and both were wrong.
        //
        // It said `min(by:)` "keeps the first row of the winning rank". First-wins IS what the
        // implementation does (`if areInIncreasingOrder(e, result) { result = e }`), but the stdlib
        // documents NO tie-break for `min(by:)`; what it documents is IRREFLEXIVITY as a
        // precondition, which is why the `<=` mutant is a genuine violation rather than merely a
        // different answer. So depend on the strict comparison because the precondition requires
        // it, not because first-wins is promised.
        //
        // It also said "the server's own order decides". It does not: `init` has already re-sorted
        // `rows` by (group, completedUnixMs descending, paneID ascending), so within a rank the
        // winner is fixed by that sort — most-recently-active first, paneID as the final tiebreak —
        // and reordering the agent.list response changes nothing. A reader trusting the old comment
        // would have concluded the opposite. Both corrections came from review.
        return rows.min { rank($0) < rank($1) }
    }

    /// EVERY DECISION THE LIVE ACTIVITY RENDERS, computed here so it is reachable by a test.
    ///
    /// The previous head moved the headline RULE into `activityLead` but left the CALL SITE
    /// in `App/LiveActivityController.state(from:)`, which no test target can see — so the
    /// one-line revert to `rows.min { $0.group.rawValue < $1.group.rawValue }` still restored
    /// the shipped defect in full and passed the entire suite. A test that pins a helper is
    /// not a test of the path. So the whole mapping lives here now and the app-side function
    /// copies fields and decides nothing.
    ///
    /// `statusWord` is a String rather than the activity's own enum because that enum sits in
    /// `Shared/`, which the widget compiles without HerdrKit. The words are exactly
    /// `AgentActivityStatus`'s raw values, and a cross-target test asserts that rather than
    /// trusting this comment.
    /// One compact roster row carried inside `ActivityContent` for the Lock Screen Live
    /// Activity (capped at 5 rows and bounded in text length to stay well below ActivityKit's
    /// 4 KB APNs payload ceiling).
    public struct ActivityRow: Equatable, Sendable {
        public let id: String
        public let name: String
        public let harness: String?
        public let context: String?
        public let statusWord: String
        public let unconfirmed: Bool
        /// When the agent entered its current state, in Unix SECONDS (the widget's `.timer`
        /// takes a Date). Same anchor as the roster badge and terminal header
        /// (`statusAnchorUnixMs`), so the lock screen cannot disagree with them.
        public let sinceUnixSeconds: Double?

        public init(
            id: String,
            name: String,
            harness: String?,
            context: String?,
            statusWord: String,
            unconfirmed: Bool,
            sinceUnixSeconds: Double? = nil
        ) {
            self.id = id
            self.name = name
            self.harness = harness
            self.context = context
            self.statusWord = statusWord
            self.unconfirmed = unconfirmed
            self.sinceUnixSeconds = sinceUnixSeconds
        }
    }

    public static let maxActivityRows = 5
    private static let maxActivityNameChars = 36
    private static let maxActivityHarnessChars = 16
    private static let maxActivityContextChars = 24

    public struct ActivityContent: Equatable, Sendable {
        public let headline: String
        public let statusWord: String
        public let needsYouCount: Int
        public let unconfirmedCount: Int
        public let workingCount: Int
        public let totalCount: Int
        public let workingSinceUnixSeconds: Double?
        public let blockedSinceUnixSeconds: Double?
        public let agentID: String?
        public let rows: [ActivityRow]
    }

    /// Priority order for the up-to-5 Lock Screen roster rows: section order
    /// (`needsYou` -> `stopped` -> `unrecognised` -> `working` -> `idle`), keeping
    /// confirmed waiting agents ahead of unconfirmed last-known guesses.
    private static func activityRowRank(_ row: AgentRow) -> Int {
        switch row.group {
        case .needsYou:     return row.hasUnconfirmedState ? 1 : 0
        case .stopped:      return 2
        case .unrecognised: return 3
        case .working:      return 4
        case .idle:         return 5
        }
    }

    private static func boundedActivityText(_ text: String, maxCharacters: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard maxCharacters > 1, trimmed.count > maxCharacters else { return trimmed }
        return String(trimmed.prefix(maxCharacters - 1)) + "…"
    }

    /// Short secondary context for a Lock Screen row: working folder's last path component and/or
    /// peer `machineLabel` (without duplicating a `machineLabel/` prefix already in the name).
    private static func activityContext(for info: AgentInfo) -> String? {
        let folder: String? = info.workingDirectory.flatMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let last = trimmed.split(separator: "/").last.map(String.init)
            return last.flatMap { $0.isEmpty ? nil : $0 }
        }
        let machine = info.machineLabel
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let raw: String?
        switch (machine, folder) {
        case let (m?, f?) where !info.displayName.hasPrefix("\(m)/"):
            raw = "\(m) · \(f)"
        case (_, let f?):
            raw = f
        case (let m?, nil):
            raw = m
        case (nil, nil):
            raw = nil
        }
        return raw.map { boundedActivityText($0, maxCharacters: maxActivityContextChars) }
    }

    /// THE ATTENTION COUNTS DIVERGE FROM THE ROSTER'S ON PURPOSE, and this is the reason.
    ///
    /// `needsYouCount` counts only `group == .needsYou`; an unrecognised agent gets its own
    /// SECTION instead, which is honest on a screen that has sections. The lock screen has
    /// none, so with the strict count an unrecognised lead produced 0, and the summary line
    /// fell through to the working branch: an amber needs-you dot above the text "N working",
    /// coloured amber, on one surface, from one list. That is the same self-contradiction as
    /// the red-Stopped-over-"2 working" defect this rule was written to remove.
    ///
    /// So a surface with no room for rows carries what the rows would have shown — exactly
    /// the argument that produced `unconfirmedNeedsYouCount`. Unrecognised rows count toward
    /// the attention total AND toward its unconfirmed portion, because "I cannot interpret
    /// this agent" is a maybe, not a fact. The line then reads "1 may need you" beside an
    /// amber dot, which agrees with itself and with `isQuiet`'s refusal to call an
    /// unrecognised roster all-clear.
    public var activityContent: ActivityContent {
        let lead = activityLead
        let word: String
        switch lead?.group {
        case .needsYou, .unrecognised: word = "needsYou"
        case .stopped:                 word = "stopped"
        case .working:                 word = "working"
        case .idle, .none:             word = "idle"
        }
        let attention = rows.filter { $0.group == .needsYou || $0.group == .unrecognised }.count
        let unconfirmed = rows.filter {
            ($0.group == .needsYou && $0.hasUnconfirmedState) || $0.group == .unrecognised
        }.count
        // Only the working state carries a start time — the headline agent's current turn is
        // approximated by its last completed-turn boundary, which is stable while it works
        // that turn, so the widget's timer does not reset on every list refresh.
        let since: Double? = word == "working"
            ? lead?.info.lastCompletedTurn?.completedUnixMs.map { Double($0) / 1000 }
            : nil
        let blockedSince: Double? = word == "needsYou"
            ? lead?.info.statusSinceUnixMs.map { Double($0) / 1000 }
            : nil
        let orderedActivityRows = rows.enumerated().sorted { lhs, rhs in
            let lr = Self.activityRowRank(lhs.element)
            let rr = Self.activityRowRank(rhs.element)
            if lr != rr { return lr < rr }
            return lhs.offset < rhs.offset
        }
        let topRows: [ActivityRow] = orderedActivityRows.prefix(Self.maxActivityRows).map { _, row in
            let rowStatusWord: String
            let rowUnconfirmed: Bool
            switch row.group {
            case .needsYou:
                rowStatusWord = "needsYou"
                rowUnconfirmed = row.hasUnconfirmedState
            case .unrecognised:
                rowStatusWord = "needsYou"
                rowUnconfirmed = true
            case .stopped:
                rowStatusWord = "stopped"
                rowUnconfirmed = false
            case .working:
                rowStatusWord = "working"
                rowUnconfirmed = false
            case .idle:
                rowStatusWord = "idle"
                rowUnconfirmed = false
            }
            let trimmedTitle = row.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawName = trimmedTitle.isEmpty ? row.info.paneID : trimmedTitle
            let harness = row.info.agent
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : Self.boundedActivityText($0, maxCharacters: Self.maxActivityHarnessChars) }
            return ActivityRow(
                id: row.info.paneID,
                name: Self.boundedActivityText(rawName, maxCharacters: Self.maxActivityNameChars),
                harness: harness,
                context: Self.activityContext(for: row.info),
                statusWord: rowStatusWord,
                unconfirmed: rowUnconfirmed,
                sinceUnixSeconds: statusAnchorUnixMs(
                    statusSinceUnixMs: row.info.statusSinceUnixMs,
                    lastCompletedUnixMs: row.info.lastCompletedTurn?.completedUnixMs
                ).map { Double($0) / 1000 }
            )
        }
        return ActivityContent(
            headline: lead?.title ?? "No agents",
            statusWord: word,
            needsYouCount: attention,
            unconfirmedCount: unconfirmed,
            workingCount: rows.filter { $0.group == .working }.count,
            totalCount: rows.count,
            workingSinceUnixSeconds: since,
            blockedSinceUnixSeconds: blockedSince,
            agentID: lead?.info.paneID,
            rows: topRows)
    }

    /// THE WORDING SPEC for "N need you", in HerdrKit so every surface can share one rule
    /// instead of each inventing its own. Three surfaces render this count: the roster
    /// header, the Live Activity lock-screen line, and the Dynamic Island. The first
    /// version qualified only the roster CARD, which is how the lock screen ended up
    /// asserting an unconfirmed state as fact.
    ///
    /// The Dynamic Island compact trailing is the one place that cannot use this: it has
    /// room for a glyph and a number, nothing more. That is a space constraint, recorded
    /// rather than pretended away.
    ///
    /// `nil` when nothing is waiting, so a caller can fall through to its own wording.
    public var needsYouSummary: String? {
        let total = needsYouCount
        guard total > 0 else { return nil }
        let unconfirmed = unconfirmedNeedsYouCount
        // Every waiting agent rests on an unconfirmed state, so the whole claim is a maybe.
        // Saying it outright beats appending a qualifier to an assertion.
        if unconfirmed >= total { return "\(total) may need you" }
        // Some confirmed, some not: lead with the fact, then name the doubt.
        if unconfirmed > 0 { return "\(total) need you · \(unconfirmed) stale" }
        return "\(total) need you"
    }

    /// True when nothing is blocked AND nothing is unrecognised. The quiet state
    /// has to mean "I checked everything", so an uninterpretable agent must
    /// prevent it — otherwise the screen says all-clear while holding a row it
    /// could not read.
    public var isQuiet: Bool {
        !rows.contains { $0.group == .needsYou || $0.group == .unrecognised }
    }

    public static func == (a: AgentList, b: AgentList) -> Bool {
        a.rows == b.rows && a.archived == b.archived
    }

    /// Builds the list from an `agent.list` response.
    ///
    /// `livePaneIDs`, when supplied, is the set of panes herdr still reports;
    /// anything absent from it is `stopped`. Passing `nil` means "no pane
    /// census available", and every row is treated as live — the ONLY safe
    /// reading, since inferring death from missing evidence would mark every
    /// agent stopped the moment a census failed to arrive.
    public init(agents: [AgentInfo], livePaneIDs: Set<String>? = nil) {
        // Archived agents are pulled out first: they never appear in a live status
        // section and never count toward "needs you" / quiet. A released pane is not
        // "live", so they carry isLive = false; their own section renders them.
        let archivedInfos = agents.filter { $0.isArchived }
        let liveInfos = agents.filter { !$0.isArchived }
        self.archived = archivedInfos
            .map { AgentRow(info: $0, isLive: false) }
            .sorted { ($0.info.archived?.at ?? "") > ($1.info.archived?.at ?? "") }
        let rows = liveInfos.map { info in
            AgentRow(info: info, isLive: livePaneIDs.map { $0.contains(info.paneID) } ?? true)
        }
        // Group order first (the screen's primary signal — "does anything need me").
        // WITHIN a group, most-recently-active first: the agent whose last turn
        // completed most recently sorts to the top, using the server's wall-clock
        // `completed_unix_ms`. Agents with no completed turn yet sort last. paneID is
        // the final tiebreak — unique and stable as the agent works — so the list only
        // reshuffles when an agent is genuinely more recent, never on an unchanged
        // refresh where every timestamp is equal.
        let ordered = rows.sorted { a, b in
            if a.group != b.group { return a.group < b.group }
            let ta = a.info.lastCompletedTurn?.completedUnixMs ?? Int64.min
            let tb = b.info.lastCompletedTurn?.completedUnixMs ?? Int64.min
            if ta != tb { return ta > tb }
            return a.info.paneID < b.info.paneID
        }
        self.rows = ordered
        self.sections = AgentGroup.allCases.compactMap { group in
            let inGroup = ordered.filter { $0.group == group }
            return inGroup.isEmpty ? nil : (group, inGroup)
        }
    }
}

/// One atomically-published roster for the app's agent list.
///
/// Agents, account labels, and the derived/sorted list belong to the same render
/// frame. Keeping them together avoids the old two-step refresh where SwiftUI first
/// laid out new agents and then laid the same rows out again with new account data.
/// The derived list is cached here so a view evaluation never re-sorts the roster for
/// each section it renders.
public struct AgentRosterSnapshot: Equatable, Sendable {
    public let agents: [AgentInfo]
    public let accounts: [CredentialAccount]
    public let agentList: AgentList
    /// Which group each row is in (`id:group`), sorted by id, so the order the
    /// rows are shown in does not enter it. The list animates its rows when this changes:
    /// an agent moving to another section, joining or leaving. A turn completing only
    /// reorders rows within their group, which happens nearly continuously with many
    /// agents working, and is not animated.
    public let groupMembership: [String]

    public init(
        agents: [AgentInfo] = [],
        accounts: [CredentialAccount] = [],
        livePaneIDs: Set<String>? = nil
    ) {
        self.agents = agents
        self.accounts = accounts
        let agentList = AgentList(agents: agents, livePaneIDs: livePaneIDs)
        self.agentList = agentList
        self.groupMembership = agentList.rows.map { "\($0.id):\($0.group.rawValue)" }.sorted()
    }
}

/// Buffers roster presentation while a reader is scrolling the agent list.
///
/// Fetching continues normally. While scrolling, each response replaces the pending
/// value, so returning to idle applies the newest server state exactly once. A response
/// equal to the displayed state clears a pending change: the server may legitimately
/// move back to its earlier state before scrolling finishes.
///
/// The transforms return a new value instead of mutating in place. The SwiftUI caller
/// can compare old/new and avoid writing `@State` at all for a no-op refresh, which is
/// the load-bearing part of the macOS scrolling fix.
public struct AgentRosterRefreshState: Equatable, Sendable {
    public private(set) var displayed: AgentRosterSnapshot
    public private(set) var pending: AgentRosterSnapshot?
    public private(set) var isScrolling: Bool

    public init(
        displayed: AgentRosterSnapshot = AgentRosterSnapshot(),
        pending: AgentRosterSnapshot? = nil,
        isScrolling: Bool = false
    ) {
        self.displayed = displayed
        self.pending = pending
        self.isScrolling = isScrolling
    }

    /// The freshest successfully-fetched value, whether or not it is on screen yet.
    /// Callers use this to preserve newer account data when a later best-effort
    /// `accounts.list` request fails during the same scroll.
    public var latest: AgentRosterSnapshot { pending ?? displayed }

    public func receiving(_ snapshot: AgentRosterSnapshot) -> AgentRosterRefreshState {
        var next = self
        if isScrolling {
            next.pending = snapshot == displayed ? nil : snapshot
        } else {
            next.pending = nil
            if snapshot != displayed { next.displayed = snapshot }
        }
        return next
    }

    public func settingScrolling(_ scrolling: Bool) -> AgentRosterRefreshState {
        guard scrolling != isScrolling else { return self }
        var next = self
        next.isScrolling = scrolling
        if !scrolling {
            if let pending, pending != displayed { next.displayed = pending }
            next.pending = nil
        }
        return next
    }
}

/// Monotonic latest-request gate for async roster refreshes.
///
/// `@MainActor` serializes state access, but it does not stop two `load()` calls
/// from interleaving at an `await`. Each load captures the token returned by
/// `begin()`, and may publish only while `accepts(_:)` remains true. Therefore an
/// older request that resumes after a newer one can never roll the roster back.
public struct AgentRosterLoadGate: Equatable, Sendable {
    private var latestToken: UInt64 = 0

    public init() {}

    public mutating func begin() -> UInt64 {
        latestToken &+= 1
        return latestToken
    }

    public func accepts(_ token: UInt64) -> Bool {
        token == latestToken
    }
}

/// Compact "time in current state" label for the agent card badge (#173): minutes
/// under an hour, hours under a day, else days — never seconds, always a few digits
/// + one letter ("5m" / "2h" / "3d"). `nil` when the daemon reported no
/// `status_since` (older server, or not yet transitioned) or the timestamp is in the
/// future (clock skew) — the card then shows no badge rather than a wrong one.
/// Parses `UsageWindow.resetsAt` into an instant. Handles BOTH shapes the server sends.
///
/// The field is documented server-side as an "opaque string; may be an epoch or
/// timestamp", and the daemon really does send epoch seconds as a string
/// (`"1787831400"`). The app parsed ISO-8601 only, so every real account's reset failed
/// to parse and the usage meter silently dropped the reset token — the feature looked
/// unimplemented rather than broken. The mock fixture used ISO, so previews and tests
/// agreed with each other and not with the server.
///
/// All-digits is read as epoch seconds; anything else is tried as ISO-8601. Returns nil
/// when absent or unparseable, so the caller shows NO token rather than a wrong one.
public func parseResetInstant(_ raw: String?) -> Date? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty { return nil }
    if trimmed.allSatisfy(\.isNumber), let epoch = TimeInterval(trimmed) {
        return Date(timeIntervalSince1970: epoch)
    }
    return isoResetParser.date(from: trimmed)
}

private let isoResetParser: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()

/// The reset token shown beside a usage bar: how much is left when the reset is near,
/// the calendar date when it is not.
///
/// Chosen by the HORIZON, not by the window's name: the daemon labels windows `5h`,
/// `weekly`, `7d` and could add more, so keying off the text would leave new labels
/// unformatted. Under an hour reports minutes, because a window resetting in 45 minutes
/// must not read "0h left".
public func usageResetLabel(resetsAt: String?, now: Date = Date()) -> String? {
    guard let reset = parseResetInstant(resetsAt) else { return nil }
    let seconds = reset.timeIntervalSince(now)
    // Already past (or clock skew): the window has reset, so promise nothing.
    guard seconds > 0 else { return nil }
    if seconds < 3600 { return "\(Int(seconds / 60))m left" }
    if seconds < 86_400 { return "\(Int(seconds / 3600))h left" }
    let formatter = DateFormatter()
    formatter.dateFormat = "MMM d"
    return formatter.string(from: reset)
}

/// The account name to show on an agent row: the account's human label when the id
/// resolves in the roster, otherwise the raw id.
///
/// Falls back to the ID rather than to nil ON PURPOSE. The whole reason routing is
/// surfaced is that an agent on an unexpected account used to be invisible; showing
/// nothing because the roster has not loaded (or no longer holds that id) would restore
/// exactly the silence being fixed. A raw id is worse-looking and still true.
public func accountDisplayLabel(accountID: String?, accounts: [CredentialAccount]) -> String? {
    guard let accountID, !accountID.isEmpty else { return nil }
    return accounts.first { $0.id == accountID }?.label ?? accountID
}

/// The single instant "how long has it been in this state" is measured from, for BOTH
/// the list card's badge and the terminal header's live timer.
///
/// There is one right answer — `status_since_unix_ms`, the moment the agent entered its
/// current state — and two screens that must not disagree about it. They did: the header
/// measured from `last_completed_turn.completed_unix_ms` instead. For an IDLE agent those
/// are the same instant (it went idle exactly when its turn completed), which is why idle
/// always matched and the mismatch stayed hidden. For a WORKING agent the completed-turn
/// stamp is the moment the PREVIOUS turn ended, so the header over-counted by the whole
/// idle gap before the current turn began.
///
/// The completed-turn value survives only as the fallback for a daemon too old to report
/// `status_since` — an approximate timer beats none, and on those servers both screens
/// still agree because both land here.
public func statusAnchorUnixMs(statusSinceUnixMs: UInt64?, lastCompletedUnixMs: Int64?) -> Int64? {
    // `Int64(exactly:)`: a decoded `status_since` past Int64's range would trap `Int64(_:)`.
    // It is not a real instant, so the completed-turn stamp stands in as for an older daemon.
    if let since = statusSinceUnixMs, let anchor = Int64(exactly: since) { return anchor }
    return lastCompletedUnixMs
}

public func compactTimeInState(sinceUnixMs: UInt64?, nowUnixMs: UInt64) -> String? {
    guard let since = sinceUnixMs, nowUnixMs >= since else { return nil }
    let seconds = (nowUnixMs - since) / 1000
    if seconds < 3600 { return "\(seconds / 60)m" }      // 0m … 59m (never seconds)
    if seconds < 86_400 { return "\(seconds / 3600)h" }  // 1h … 23h
    return "\(seconds / 86_400)d"                         // 1d …
}

/// Per-pane live `AgentInfo` for open panes, shared between the agents list and
/// mounted pane slots.
public struct AgentPaneTracker: Equatable, Sendable {
    public private(set) var agents: [String: AgentInfo] = [:]

    public init() {}

    /// Decides whether `live` should replace `current` for the same pane.
    /// Keeps the prior agent only when the same named agent transiently loses its
    /// composer without entering a menu/blocked state.
    public static func shouldAdopt(live: AgentInfo, over current: AgentInfo?,
                                   router: InputRouter = InputRouter()) -> Bool {
        let sameNamedAgent = live.name != nil && live.name == current?.name
        let priorWasIntent = current.map { router.mode(for: $0) == .intent } ?? false
        let liveLostComposer = sameNamedAgent && router.mode(for: live) != .intent
        if priorWasIntent && liveLostComposer && !live.isAwaitingMenuInput { return false }
        return true
    }

    public func agent(for paneID: String, fallback: AgentInfo? = nil) -> AgentInfo? {
        agents[paneID] ?? fallback
    }

    @discardableResult
    public mutating func sync(agent info: AgentInfo, router: InputRouter = InputRouter()) -> Bool {
        guard !info.paneID.isEmpty else { return false }
        let current = agents[info.paneID]
        guard Self.shouldAdopt(live: info, over: current, router: router) else { return false }
        guard current != info else { return false }
        agents[info.paneID] = info
        return true
    }

    public mutating func sync(agents roster: [AgentInfo], router: InputRouter = InputRouter()) {
        for info in roster {
            sync(agent: info, router: router)
        }
    }

    public func changedPaneIDs(from previous: AgentPaneTracker) -> Set<String> {
        var changed: Set<String> = []
        for (paneID, info) in agents where previous.agents[paneID] != info {
            changed.insert(paneID)
        }
        for paneID in previous.agents.keys where agents[paneID] == nil {
            changed.insert(paneID)
        }
        return changed
    }
}
