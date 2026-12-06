import Foundation

// Prompt history's read once seen: a finished reply turns read once the owner sees it in its
// agent's chat. Pure and unit-tested on Linux (`PromptLogAutoReadTests`); the app hands it the
// chat on screen and sends what it returns through `prompt_log.mark_read`, as a tap on the
// reply would. It mirrors herdrup desktop's rules (`chatJumpMine.ts` drawnTurns,
// `promptLogModel.ts` PromptLogAutoRead), with the legacy owner rule only: this app does not
// read `transcript_owner_origin`, so an owner's prompt may own any turn not marked `other`.

/// Which drawn turns of a chat could be a logged prompt's, proven by herdr's preview of its
/// reply. The transcript carries no prompt log id: a turn is matched by its prompt's author,
/// words and stamp, and proven by its last reply having exactly the preview herdr logged.
public enum PromptLogReplyMatch {
    /// How far a transcript prompt's stamp may lie before its log entry's creation when herdr
    /// logged it on detecting it in the terminal (prompt_log.rs TERMINAL_TEXT_MATCH_WINDOW_MS),
    /// and, for a logged prompt without text, after it.
    public static let stampSlopMs: Int64 = 60_000
    /// The bytes herdr keeps of a reply (prompt_log.rs MAX_REPLY_BYTES).
    static let maxReplyBytes = 512

    /// The earliest a logged prompt's user entry, which starts its turn, may be stamped: its
    /// creation (herdr logs an app prompt as it sends it), or the slop before it for a terminal
    /// prompt herdr logged on detecting it. Signed: a stamp near zero must not wrap.
    public static func earliestTurnStart(_ entry: PromptLogEntry) -> Int64 {
        let created = Int64(clamping: entry.createdUnixMs)
        return entry.via == .terminal ? created - stampSlopMs : created
    }

    /// `reply` as herdr previews it in the prompt log: trimmed of Unicode White_Space (Rust's
    /// `str::trim`: U+0085 too, never U+FEFF), then cut to 512 bytes of UTF-8 on a char boundary
    /// (prompt_log.rs truncate_reply), interior whitespace kept. Worked on scalars, as Rust's
    /// chars are: a cut never splits a scalar, but may split a grapheme.
    public static func preview(_ reply: String) -> String {
        let scalars = reply.unicodeScalars
        var start = scalars.startIndex
        var end = scalars.endIndex
        while start < end, isRustWhitespace(scalars[start]) { start = scalars.index(after: start) }
        while start < end {
            let last = scalars.index(before: end)
            guard isRustWhitespace(scalars[last]) else { break }
            end = last
        }
        var cut = start
        var bytes = 0
        while cut < end {
            let size = UTF8.width(scalars[cut])
            if bytes + size > maxReplyBytes { break }
            bytes += size
            cut = scalars.index(after: cut)
        }
        return String(scalars[start..<cut])
    }

    /// The turns of `entries` the chat draws (`drawn`: the reply rows on screen, by entry id) that
    /// could be `entry`'s, by the id of the user entry that starts each. One is when its prompt
    /// could be the entry's (`couldBe`), its last loaded reply is drawn, final, and has exactly
    /// the entry's reply preview, and its origin allows the entry's author. A turn ends at the
    /// next prompt, handover (relay), compaction (summary) or turn end. An entry without a
    /// preview (stopped, or an agent that reports none) has none.
    public static func drawnTurns(_ entries: [TranscriptEntry], entry: PromptLogEntry,
                                  drawn: Set<String>) -> [String] {
        guard let reply = entry.reply, !reply.isEmpty else { return [] }
        let bounds = Bounds(entry)
        return turns(of: entries, bounds).compactMap { turn in
            // Drawn membership first: a reply off screen is not read at all.
            guard let last = turn.last, drawn.contains(last.id), endsWith(last, preview: reply),
                  originMayBe(bounds.author, turn.start) else { return nil }
            return turn.start.id
        }
    }

    /// A logged prompt's matching inputs, prepared once per lookup.
    private struct Bounds {
        let created: Int64
        /// `earliestTurnStart`.
        let from: Int64
        /// Its recorded completion: a turn started after it is not its own.
        let completed: Int64
        /// Its text with whitespace runs collapsed, "" when none is logged yet.
        let text: String
        let truncated: Bool
        let author: PromptLogAuthor

        init(_ entry: PromptLogEntry) {
            created = Int64(clamping: entry.createdUnixMs)
            from = PromptLogReplyMatch.earliestTurnStart(entry)
            completed = entry.repliedUnixMs.map { Int64(clamping: $0) } ?? .max
            text = PromptLogReplyMatch.collapse(entry.text ?? "")
            truncated = entry.textTruncated
            author = entry.author
        }
    }

    private struct Turn {
        let start: TranscriptEntry
        var last: TranscriptEntry?
    }

    /// The loaded turns that could be a logged prompt's (`couldBe`), each with its last loaded
    /// reply. One pass over the entries.
    private static func turns(of entries: [TranscriptEntry], _ bounds: Bounds) -> [Turn] {
        var turns: [Turn] = []
        var open = false
        for entry in entries {
            switch entry.kind {
            case .user, .relay, .summary, .turnEnd:
                open = couldBe(bounds, entry)
                if open { turns.append(Turn(start: entry, last: nil)) }
            case .reply:
                if open { turns[turns.count - 1].last = entry }
            default:
                break
            }
        }
        return turns
    }

    /// Whether a transcript entry could be the user entry a logged prompt logged: a stamped
    /// prompt of the same author, stamped from `bounds.from` on and by its recorded completion,
    /// with the prompt's words, or, with no text logged yet, within the slop of its creation.
    private static func couldBe(_ bounds: Bounds, _ entry: TranscriptEntry) -> Bool {
        guard case .user(let text, let author, _) = entry.kind else { return false }
        let stamp = Int64(clamping: entry.tsMs)
        guard stamp > 0, stamp >= bounds.from, stamp <= bounds.completed else { return false }
        switch (author, bounds.author) {
        case (.owner, .owner), (.guest, .guest): break
        default: return false
        }
        if bounds.text.isEmpty { return abs(stamp - bounds.created) <= stampSlopMs }
        return saidAs(bounds.text, truncated: bounds.truncated, said: collapse(text))
    }

    /// Whether a turn's origin allows it to be a prompt `author` sent: a guest's prompt, which
    /// herdr brokers and marks `other`, any; an owner's, any but `other` (herdrup #899).
    private static func originMayBe(_ author: PromptLogAuthor, _ start: TranscriptEntry) -> Bool {
        guard author == .owner, case .user(_, _, let origin) = start.kind else { return true }
        return origin != .other
    }

    /// Whether `last` is a final reply whose herdr preview is exactly `preview`: compared by
    /// scalars, since Swift's `==` would equate canonically equivalent strings herdr keeps apart.
    private static func endsWith(_ last: TranscriptEntry, preview: String) -> Bool {
        guard case .reply(let text, let final) = last.kind, final else { return false }
        return Self.preview(text).unicodeScalars.elementsEqual(preview.unicodeScalars)
    }

    /// Whether a prompt said `said` may be one logged as `text` (both collapsed): the same, or
    /// starting with it where herdr truncated the logged text.
    static func saidAs(_ text: String, truncated: Bool, said: String) -> Bool {
        truncated
            ? said.unicodeScalars.starts(with: text.unicodeScalars)
            : said.unicodeScalars.elementsEqual(text.unicodeScalars)
    }

    /// `text` with every whitespace run collapsed to one space and the ends trimmed, as desktop
    /// compares prompts (JavaScript's `\s`).
    static func collapse(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var gap = false
        for scalar in text.unicodeScalars {
            if isPatternWhitespace(scalar) {
                gap = !out.isEmpty
                continue
            }
            if gap {
                out.append(" ")
                gap = false
            }
            out.append(scalar)
        }
        return String(out)
    }

    /// Unicode White_Space, what Rust's `str::trim` strips.
    private static func isRustWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F,
             0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    /// JavaScript's `\s`: Unicode White_Space without U+0085, plus U+FEFF.
    private static func isPatternWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x85: return false
        case 0xFEFF: return true
        default: return isRustWhitespace(scalar)
        }
    }
}

/// Where the owner can see a chat's reply row: in the scroll view's visible span, below the
/// page's header and above the composer. The header floats over the chat's top (its rows scroll
/// on up under it) and the composer grows upward over the chat's bottom (its extra lines, toolbar
/// and attachments float over the rows), neither shrinking the scroll view, so a row behind
/// either is not seen.
public enum PromptLogSeenViewport {
    /// Whether a row spanning `rowTop..<rowBottom` shows in a scroll view whose visible span is
    /// `visibleTop..<visibleBottom`, the header covering its top `headerCover` points and the
    /// composer its bottom `composerCover` points. All in one vertical coordinate space, growing
    /// downward. Shows means a non-empty span of the row lies in the exposed span: an empty row,
    /// or covers that leave the viewport no exposed span (the composer can overshoot past the
    /// viewport's top while dragged), shows nothing.
    public static func exposes(rowTop: Double, rowBottom: Double, visibleTop: Double,
                               visibleBottom: Double, headerCover: Double, composerCover: Double) -> Bool {
        let exposedTop = visibleTop + max(0, headerCover)
        let exposedBottom = visibleBottom - max(0, composerCover)
        return max(rowTop, exposedTop) < min(rowBottom, exposedBottom)
    }
}

/// What a reply row reported of itself while on screen: the transcript revision it was laid out
/// from, the header and composer covers its visibility was computed under, and when it was
/// taken. The row's position and the covers' heights reach the chat by separate geometry
/// callbacks in no set order, so a row may be sampled under a cover about to be replaced; a
/// sample proves the row seen only once it has held, current, for the dwell (`isSeen`).
public struct PromptLogRowSample: Equatable, Sendable {
    /// The chat's transcript revision (bumped with every change of its turns) the row showed.
    public let revision: Int
    /// How far the composer covered the chat's bottom when the row was found exposed.
    public let cover: Double
    /// How far the page's header covered the chat's top when the row was found exposed (0 where
    /// nothing floats over the chat).
    public let headerCover: Double
    /// When the row was found exposed under `revision` and the covers, in seconds of a monotonic
    /// clock (the app's `ProcessInfo.systemUptime`). A row that reports the same revision and
    /// covers again keeps its first stamp.
    public let taken: Double

    public init(revision: Int, cover: Double, headerCover: Double = 0, taken: Double) {
        self.revision = revision
        self.cover = cover
        self.headerCover = headerCover
        self.taken = taken
    }

    /// Whether the sample is laid out from the turns the chat holds now (a reply replaced in
    /// place under its id is not seen from where its old row was) under the covers the header
    /// and the composer have now (one that grew since may hide the row). Anything else waits for
    /// the row to report again.
    public func isCurrent(revision: Int, cover: Double, headerCover: Double = 0) -> Bool {
        self.revision == revision && self.cover == cover && self.headerCover == headerCover
    }

    /// When the sample proves its row seen, if it is current: `PromptLogAutoRead.seenDwell`
    /// after it was taken and after `since`, the last time the chat's evidence changed (it
    /// showed, its turns or a cover changed). Nil for a stale sample. The dwell is a reading
    /// threshold: a row glimpsed for less than it is not read. Internal: the app gets the
    /// eligible set and the next deadline from `PromptLogSeenChat`.
    func seenAt(revision: Int, cover: Double, headerCover: Double = 0, since: Double = -.infinity) -> Double? {
        guard isCurrent(revision: revision, cover: cover, headerCover: headerCover) else { return nil }
        return max(taken, since) + PromptLogAutoRead.seenDwell
    }

    /// Whether the sample proves its row seen at `now` (tests): current, and held for the
    /// dwell since it was taken and since `since`.
    func isSeen(revision: Int, cover: Double, headerCover: Double = 0, now: Double,
                since: Double = -.infinity) -> Bool {
        guard let at = seenAt(revision: revision, cover: cover, headerCover: headerCover, since: since) else {
            return false
        }
        return now >= at
    }
}

/// Whether the owner sees a pane's chat at all: it is the pane's shown view, the pane is in
/// front, the app is active, and nothing the app presents (a sheet, a popover, a full-screen
/// cover, a picker) lies over it. While any of that fails, no reply of it is read.
public enum PromptLogChatVisibility {
    public static func seen(showingChat: Bool, inFront: Bool, appActive: Bool, covered: Bool) -> Bool {
        showingChat && inFront && appActive && !covered
    }
}

/// The chat the owner sees: its pane, and which of its drawn turns could be a logged prompt's.
public struct PromptLogSeenChat {
    /// The pane whose chat shows (`AgentInfo.paneID`, alias-qualified for a federated one).
    public let paneID: String
    /// The drawn turns that could be an entry's (`PromptLogReplyMatch.drawnTurns`).
    let turns: (PromptLogEntry) -> [String]

    /// Any candidate turns, to test the assignment over synthetic graphs: the app hands in
    /// what it draws (the public initializer), never turns of its own choosing.
    init(paneID: String, turns: @escaping (PromptLogEntry) -> [String]) {
        self.paneID = paneID
        self.turns = turns
    }

    /// `entries`: the chat's loaded transcript (a fresh read of it), whose turns the chat drew
    /// as `revision` (bumped on every change of them), the composer covering its bottom
    /// `cover` points and the page's header its top `headerCover` points now; `drawnReplies`:
    /// the reply rows on screen, by entry id, each with the sample it reported; `since`: when
    /// the chat last showed or its turns or a cover last changed; `now`: the sample clock now.
    /// Only samples seen by `now` (`PromptLogRowSample.isSeen`) count: the transcript replaces a
    /// reply in place under its id (progress turned final), and the covers grow over rows, so a
    /// row laid out from other entries or under other covers proves nothing, and one sampled
    /// just before a cover changed proves nothing until it held for the dwell.
    public init(paneID: String, entries: [TranscriptEntry], revision: Int, cover: Double,
                headerCover: Double = 0, drawnReplies: [String: PromptLogRowSample],
                since: Double = -.infinity, now: Double) {
        var drawn = Set<String>()
        var pending: Double?
        for (id, sample) in drawnReplies {
            guard let at = sample.seenAt(revision: revision, cover: cover, headerCover: headerCover,
                                         since: since) else { continue }
            if now >= at {
                drawn.insert(id)
            } else {
                pending = min(pending ?? at, at)
            }
        }
        self.init(paneID: paneID) {
            PromptLogReplyMatch.drawnTurns(entries, entry: $0, drawn: drawn)
        }
        drawsNothing = drawn.isEmpty
        pendingUntil = pending
    }

    /// No drawn reply is seen yet: nothing to read now.
    public private(set) var drawsNothing = false
    /// The earliest a current reply row not yet seen will be (`PromptLogRowSample.seenAt`):
    /// when to read again if nothing else changes. Nil when none waits.
    public private(set) var pendingUntil: Double?
}

/// Read once seen's state: which replies went while the chat shown shows. A reply is sent once
/// while that chat stays shown; another chat, or none (hidden, app inactive), starts over, so a
/// reply herdr refused is tried again when its chat shows again.
public struct PromptLogAutoRead {
    /// How long a reply row's current sample must hold, the chat seen throughout, before the
    /// reply counts as seen (`PromptLogRowSample.isSeen`).
    public static let seenDwell: Double = 0.5

    private var shownPane = ""
    /// `PromptLogItem.id`s sent while `shownPane` shows.
    private var sent: Set<String> = []

    public init() {}

    /// The replies to mark read now. `chat`: the chat the owner sees (nil when none shows or
    /// the app is not active); `batches`: the log as shown (marks in flight applied);
    /// `agents`: the board, to find each prompt's agent (`PromptLogItem.matchedAgent`).
    public mutating func next(_ chat: PromptLogSeenChat?, batches: [PromptLogMachineBatch],
                              agents: [AgentInfo]) -> [PromptLogItem] {
        let pane = chat?.paneID ?? ""
        if pane != shownPane {
            shownPane = pane
            sent.removeAll()
        }
        guard let chat else { return [] }
        let evidence = DrawnEvidence(chat: chat, batches: batches, agents: agents)
        var items: [PromptLogItem] = []
        for batch in batches {
            for entry in batch.entries {
                let item = PromptLogItem(entry: entry, machineAlias: batch.machineAlias,
                                         machineLabel: batch.machineLabel)
                guard entry.canMarkRead, !sent.contains(item.id), evidence.ofChat(item),
                      evidence.proves(item) else { continue }
                sent.insert(item.id)
                items.append(item)
            }
        }
        return items
    }

    /// `items` as `prompt_log.mark_read`s: one per machine, by alias.
    public static func marks(_ items: [PromptLogItem]) -> [PromptLogMark] {
        Dictionary(grouping: items) { $0.machineAlias ?? "" }
            .compactMap { _, items -> PromptLogMark? in
                guard let first = items.first else { return nil }
                return PromptLogMark(machineAlias: first.machineAlias, ids: items.map(\.entry.id))
            }
            .sorted { ($0.machineAlias ?? "") < ($1.machineAlias ?? "") }
    }

    /// `group` split into its connected sets: items linked through the turns they share. Each
    /// turn's sharer list is walked once (a turn is in one set), so the walk is linear in the
    /// links however many items share a turn.
    static func sharedSets<Item>(_ group: [Item], key: (Item) -> String,
                                 turns: (Item) -> [String]) -> [[Item]] {
        var sharing: [String: [Item]] = [:]
        for item in group {
            for turn in turns(item) { sharing[turn, default: []].append(item) }
        }
        var linked = Set<String>()
        var expanded = Set<String>()
        var sets: [[Item]] = []
        for first in group {
            guard linked.insert(key(first)).inserted else { continue }
            var set = [first]
            var index = 0
            while index < set.count {
                for turn in turns(set[index]) where expanded.insert(turn).inserted {
                    for next in sharing[turn] ?? [] where linked.insert(key(next)).inserted {
                        set.append(next)
                    }
                }
                index += 1
            }
            sets.append(set)
        }
        return sets
    }
}

/// What one decision knows of the chat's drawn turns: each entry's candidate turns are read at
/// most once, and the log at most once.
///
/// A preview matching a drawn turn proves the text, not whose turn it is: the agent's entries
/// with the same preview (two queued copies of a prompt both answered "Done.", or long replies
/// that differ past herdr's cut) compete for the drawn turns, and each turn is one entry's. Such
/// an entry is proven only when every largest assignment of alike entries (same machine and
/// preview, read or not) to distinct candidate turns gives it one: when the turns can't be
/// accounted for without it. Only the loaded pages are known: while a machine has older pages
/// unread, an entry there could own a turn of any entry in the reply's connected set, unless a
/// loaded entry of the agent finished before the earliest any member's turn may start (an agent
/// takes its prompts in order); otherwise the reply stays unread.
private final class DrawnEvidence {
    private struct AlikeKey: Hashable {
        let machine: String
        let reply: String
    }

    private struct Page {
        let older: Bool
        /// The earliest recorded completion of the agent's loaded entries.
        var firstDone: Int64?
    }

    private let chat: PromptLogSeenChat
    private let batches: [PromptLogMachineBatch]
    private let agents: [AgentInfo]
    private var turnsOf: [String: [String]] = [:]
    private var alike: [AlikeKey: [PromptLogItem]] = [:]
    private var pages: [String: Page] = [:]
    private var scanned = false
    /// Each alike group's proven item ids.
    private var provenOf: [AlikeKey: Set<String>] = [:]

    init(chat: PromptLogSeenChat, batches: [PromptLogMachineBatch], agents: [AgentInfo]) {
        self.chat = chat
        self.batches = batches
        self.agents = agents
    }

    /// Whether `item` is a prompt to the chat's agent.
    func ofChat(_ item: PromptLogItem) -> Bool {
        item.matchedAgent(in: agents)?.paneID == chat.paneID
    }

    func proves(_ item: PromptLogItem) -> Bool {
        guard !turns(item).isEmpty else { return false }
        scan()
        let key = Self.alikeKey(item)
        guard let group = alike[key] else { return provenIn([item]).contains(item.id) }
        if let proven = provenOf[key] { return proven.contains(item.id) }
        let proven = provenIn(group)
        provenOf[key] = proven
        return proven.contains(item.id)
    }

    private static func alikeKey(_ item: PromptLogItem) -> AlikeKey {
        AlikeKey(machine: item.machineAlias ?? "", reply: item.entry.reply ?? "")
    }

    private func turns(_ item: PromptLogItem) -> [String] {
        if let turns = turnsOf[item.id] { return turns }
        let turns = chat.turns(item.entry)
        turnsOf[item.id] = turns
        return turns
    }

    /// The chat agent's entries with a reply preview, by machine and preview; and per machine,
    /// whether older pages are unread and the earliest completion of the agent's loaded entries.
    private func scan() {
        guard !scanned else { return }
        scanned = true
        for batch in batches {
            let machine = batch.machineAlias ?? ""
            var page = Page(older: batch.hasOlder, firstDone: nil)
            for entry in batch.entries {
                let item = PromptLogItem(entry: entry, machineAlias: batch.machineAlias,
                                         machineLabel: batch.machineLabel)
                guard ofChat(item) else { continue }
                if let replied = entry.repliedUnixMs {
                    let done = Int64(clamping: replied)
                    page.firstDone = min(page.firstDone ?? done, done)
                }
                guard let reply = entry.reply, !reply.isEmpty else { continue }
                alike[Self.alikeKey(item), default: []].append(item)
            }
            pages[machine] = page
        }
    }

    /// The ids of `group`'s items every largest assignment to distinct candidate turns gives a
    /// turn: one largest assignment (augmenting paths), then the items it leaves without a turn
    /// hand theirs on along alternating paths (an item takes a turn its holder then gives up); a
    /// holder reached that way can be left without one. The other holders are proven, but for
    /// the connected sets an entry on the machine's unread older pages could join.
    private func provenIn(_ group: [PromptLogItem]) -> Set<String> {
        var owner: [String: PromptLogItem] = [:]
        func assign(_ item: PromptLogItem, _ seen: inout Set<String>) -> Bool {
            for turn in turns(item) where seen.insert(turn).inserted {
                if let held = owner[turn], !assign(held, &seen) { continue }
                owner[turn] = item
                return true
            }
            return false
        }
        for item in group {
            var seen = Set<String>()
            _ = assign(item, &seen)
        }
        let holders = Set(owner.values.map(\.id))
        var spare = group.filter { !holders.contains($0.id) }
        var reached = Set(spare.map(\.id))
        var index = 0
        while index < spare.count {
            for turn in turns(spare[index]) {
                if let held = owner[turn], reached.insert(held.id).inserted { spare.append(held) }
            }
            index += 1
        }
        var proven = holders.subtracting(reached)
        guard let first = group.first, let page = pages[first.machineAlias ?? ""], page.older
        else { return proven }
        let sets = PromptLogAutoRead.sharedSets(group, key: \.id, turns: { self.turns($0) })
        for set in sets {
            let cutOff = set.allSatisfy { member in
                page.firstDone.map { $0 < PromptLogReplyMatch.earliestTurnStart(member.entry) } ?? false
            }
            if !cutOff { proven.subtract(set.map(\.id)) }
        }
        return proven
    }
}
