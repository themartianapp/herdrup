import Foundation

// What a background job reports while it runs, as one timeline in the chat (owner 2026-12-29):
// omp writes a note (`source: "other"`, title `Background job LABEL (COMMAND…`) for every new
// matching line of a job that still runs, and a note (`source: "async_result"`) when it ends.
// Pure model in HerdrKit so it is unit-tested on Linux.

/// One report or ending note inside a job timeline.
public struct JobTimelineReport: Sendable, Equatable, Identifiable {
    /// The note's entry id; for a further job of a note about several, with its place behind it.
    public let id: String
    public let tsMs: UInt64
    public let note: TranscriptNote

    public init(id: String, tsMs: UInt64, note: TranscriptNote) {
        self.id = id
        self.tsMs = tsMs
        self.note = note
    }
}

/// What a background job reported while it ran, oldest first, and the note that tells its end once
/// there is one. `startMs` is 0 where the chat does not hold the step that started it.
public struct JobTimelineRow: Sendable, Equatable, Identifiable {
    /// Stable row id: the first report's entry id.
    public let id: String
    public let name: String
    public var reports: [JobTimelineReport]
    public var end: JobTimelineReport?
    public let startMs: UInt64
    /// When the job ended, also where one note tells the end of several and stays a row of its own.
    public var endMs: UInt64?
    public var running: Bool

    public init(
        id: String,
        name: String,
        reports: [JobTimelineReport],
        end: JobTimelineReport? = nil,
        startMs: UInt64 = 0,
        endMs: UInt64? = nil,
        running: Bool = false
    ) {
        self.id = id
        self.name = name
        self.reports = reports
        self.end = end
        self.startMs = startMs
        self.endMs = endMs
        self.running = running
    }

    private static func foldKey(_ report: String) -> String { "job-fold:" + report }
    private static func closedKey(_ report: String) -> String { "job-fold-closed:" + report }

    /// The keys in `expanded` that hold this timeline's fold open; none once the reader closed it.
    public func openFoldKeys(in expanded: Set<String>) -> [String] {
        guard isFoldOpen(in: expanded) else { return [] }
        return reports.map { Self.foldKey($0.id) }.filter(expanded.contains)
    }

    /// What the reader last did with the fold, nil when never touched. The latest marked report tells:
    /// a press marks every loaded one, and those not loaded then are always earlier ones.
    private func lastChoice(in expanded: Set<String>) -> Bool? {
        guard !expanded.isEmpty else { return nil }
        for report in reports.reversed() {
            if expanded.contains(Self.foldKey(report.id)) { return true }
            if expanded.contains(Self.closedKey(report.id)) { return false }
        }
        return nil
    }

    /// Every entry id absorbed by this timeline (all reports plus its end note if any).
    public var joinedIDs: [String] {
        var ids = reports.map(\.id)
        if let end { ids.append(end.id) }
        return ids
    }

    /// True when the folded middle reports of this timeline are expanded in `expanded`.
    public func isFoldOpen(in expanded: Set<String>) -> Bool {
        lastChoice(in: expanded) == true
    }

    /// Sets whether the folded middle reports of this timeline are expanded in `expanded`.
    public func setFoldOpen(_ open: Bool, in expanded: inout Set<String>) {
        // By every report: an older page can bring earlier ones, a reload can drop the first.
        for report in reports {
            let (now, before) = open
                ? (Self.foldKey(report.id), Self.closedKey(report.id))
                : (Self.closedKey(report.id), Self.foldKey(report.id))
            expanded.insert(now)
            expanded.remove(before)
        }
    }

    /// Brings the fold keys in `expanded` in step with the timelines `jobs` now in the chat: a fold
    /// the reader opened or closed also counts its newly joined reports, so it stays that way when a
    /// reload keeps only those. Keys of reports not loaded now stay: not loaded is not closed.
    public static func syncFoldKeys(of jobs: [JobTimelineRow], in expanded: inout Set<String>) {
        for job in jobs {
            if let open = job.lastChoice(in: expanded) {
                job.setFoldOpen(open, in: &expanded)
            }
        }
    }

    /// Toggles whether the folded middle reports of this timeline are expanded in `expanded`.
    public func toggleFold(in expanded: inout Set<String>) {
        setFoldOpen(!isFoldOpen(in: expanded), in: &expanded)
    }

    /// What search reads of this timeline: its name, every report's title and body, and its end.
    public var searchText: String {
        var parts = [name]
        for report in reports {
            if !report.note.title.isEmpty { parts.append(report.note.title) }
            if !report.note.body.isEmpty { parts.append(report.note.body) }
        }
        if let end {
            if !end.note.title.isEmpty { parts.append(end.note.title) }
            if !end.note.body.isEmpty { parts.append(end.note.body) }
        }
        return parts.joined(separator: "\n")
    }

    /// True when `query` matches text inside a currently folded report.
    public func foldedContainsMatch(query: String) -> Bool {
        guard !query.isEmpty else { return false }
        let folded = JobTimeline.shownReports(for: self).folded
        guard !folded.isEmpty else { return false }
        return folded.contains { report in
            let text = report.note.title + "\n" + report.note.body
            return !TranscriptSearch.matches(in: text, query: query, limit: 1).isEmpty
        }
    }
}

/// Which reports a timeline draws before the fold, inside the fold, and after the fold.
public struct ShownJobReports: Sendable, Equatable {
    public let before: [JobTimelineReport]
    public let folded: [JobTimelineReport]
    public let after: [JobTimelineReport]

    public init(before: [JobTimelineReport], folded: [JobTimelineReport], after: [JobTimelineReport]) {
        self.before = before
        self.folded = folded
        self.after = after
    }
}

/// How the ending line of a job timeline is labelled and marked.
public struct JobTimelineEndLine: Sendable, Equatable {
    public let text: String
    public let state: AgentJobState
    public let sheetTitle: String

    public init(text: String, state: AgentJobState, sheetTitle: String) {
        self.text = text
        self.state = state
        self.sheetTitle = sheetTitle
    }
}

/// Output of `JobTimeline.timelines(entries:working:startCache:)`.
public struct JobTimelinesResult: Sendable, Equatable {
    /// The timelines keyed by the entry id of the note with their first report, whose place in the
    /// chat they take.
    public let rows: [String: [JobTimelineRow]]
    /// The entries without the later reports and single-job endings absorbed into a timeline.
    public let entries: [TranscriptEntry]

    public init(rows: [String: [JobTimelineRow]], entries: [TranscriptEntry]) {
        self.rows = rows
        self.entries = entries
    }
}

/// Classification of a chat row for hiding wait-only work under a timeline.
public enum JobTimelineRowKind {
    case job(JobTimelineRow)
    case work(TranscriptWork)
    /// A row that does not end a timeline: a note or a plan.
    case passing
    case other
}

/// Remembers the starting step found for each timeline's first report so rebuilding rows on every
/// poll does not scan all earlier steps again. Looked for again only once an older page arrives
/// and changes the oldest entry id.
public final class JobTimelineStartCache {
    fileprivate struct CachedStart {
        let oldestID: String
        let command: String
        let stepID: String?
        let intent: String?
        let tsMs: UInt64
    }

    fileprivate var starts: [String: CachedStart] = [:]
    fileprivate var bareDetails: [String: (detail: String, bare: String)] = [:]

    public init() {}
}

public enum JobTimeline {
    private static let jobReportRegex = try! NSRegularExpression(
        pattern: #"^Background job (\S+) \(([\s\S]*)$"#,
        options: []
    )
    private static let supervisedProcessRegex = try! NSRegularExpression(
        pattern: #"^Supervised process (\S+) (is still running|has since ended)\b"#,
        options: []
    )
    /// The first line of a further job in a note about several.
    private static let partRegex = try! NSRegularExpression(
        pattern: #"^(?:Background job \S+ \(.*\)|Supervised process \S+) (?:is still running|has since ended)\b.*$"#,
        options: [.anchorsMatchLines]
    )
    private static let stateRegex = try! NSRegularExpression(
        pattern: #"\) (?:is still running|has since ended)\b"#,
        options: []
    )
    private static let isRunning = "is still running"
    private static let hasEnded = "has since ended"
    /// herdr's cut of a title (`NOTE_TITLE_MAX_CHARS`).
    private static let titleMax = 120
    /// omp's own last lines under what the job wrote.
    private static let trailerRegex = try! NSRegularExpression(
        pattern: #"^(?:… plus \d+ not shown\b|It matched too often: )"#,
        options: []
    )
    private static let singleEndedRegex = try! NSRegularExpression(
        pattern: #"^Background job (\S+) (?:\(|has )"#,
        options: []
    )
    private static let multiEndedRegex = try! NSRegularExpression(
        pattern: #"^── Job (\S+) \("#,
        options: [.anchorsMatchLines]
    )
    private static let minCommand = 8
    private static let rivalMs: UInt64 = 5 * 60_000

    /// What one job reported in a note: `note` is the whole one, or the job's part of a note about
    /// several. `label` is omp's, `command` as far as a title holds it.
    struct Report {
        let label: String
        let command: String
        let ended: Bool
        let note: TranscriptNote
    }

    /// What a report's first line says. A job's line changes behind its command as the job ends,
    /// also where the title is cut within those words, so they are no part of the command.
    private static func readHead(_ line: String) -> (label: String, command: String, ended: Bool)? {
        if let match = supervisedProcessRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
           let label = Range(match.range(at: 1), in: line), let state = Range(match.range(at: 2), in: line) {
            return (String(line[label]), "", line[state] == hasEnded)
        }
        let scalars = line.unicodeScalars
        let title = scalars.count > titleMax ? String(scalars.prefix(titleMax - 1)) + "…" : line
        guard let match = jobReportRegex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
              let label = Range(match.range(at: 1), in: title),
              let rest = Range(match.range(at: 2), in: title) else { return nil }
        var command = String(title[rest])
        if let state = stateRegex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
           let at = Range(state.range, in: command) {
            command = String(command[..<at.lowerBound])
        } else if command.hasSuffix("…"), let close = command.range(of: ") ", options: .backwards) {
            let cut = String(command[close.upperBound...].dropLast())
            if cut.isEmpty || isRunning.hasPrefix(cut) || hasEnded.hasPrefix(cut) {
                command = String(command[..<close.lowerBound])
            }
        }
        return (String(title[label]), command, line.contains(") " + hasEnded))
    }

    /// The reports a note holds: omp puts those of several jobs into one, each under its own line.
    static func reported(note: TranscriptNote) -> [Report] {
        guard note.source == .other, let head = readHead(note.title) else { return [] }
        let body = note.body
        let lines = partRegex.matches(in: body, range: NSRange(body.startIndex..., in: body))
            .compactMap { Range($0.range, in: body) }
        guard !lines.isEmpty else {
            return [Report(label: head.label, command: head.command, ended: head.ended, note: note)]
        }
        func part(_ title: String, _ text: Substring) -> TranscriptNote {
            TranscriptNote(source: note.source, title: title, from: note.from,
                           body: text.trimmingCharacters(in: .whitespacesAndNewlines), messageIDs: note.messageIDs)
        }
        var found = [Report(label: head.label, command: head.command, ended: head.ended,
                            note: part(note.title, body[..<lines[0].lowerBound]))]
        for (index, line) in lines.enumerated() {
            let title = String(body[line])
            guard let head = readHead(title) else { continue }
            let end = index + 1 < lines.count ? lines[index + 1].lowerBound : body.endIndex
            found.append(Report(label: head.label, command: head.command, ended: head.ended,
                                note: part(title, body[line.upperBound..<end])))
        }
        return found
    }

    /// The labels of the jobs an ending is about, each with the note that says how it ended, if one
    /// tells only that.
    private static func endings(note: TranscriptNote) -> [(label: String, end: TranscriptNote?)] {
        let services = AgentMessages.serviceEnds(note: note)
        if !services.isEmpty {
            return services.compactMap { end in
                AgentMessages.serviceEnd(title: end.title).map { (label: $0.name, end: end) }
            }
        }
        guard note.source == .asyncResult else { return [] }
        let title = note.title
        let titleRange = NSRange(title.startIndex..., in: title)
        if let match = singleEndedRegex.firstMatch(in: title, range: titleRange),
           let labelRange = Range(match.range(at: 1), in: title) {
            return [(label: String(title[labelRange]), end: note)]
        }
        let body = note.body
        let bodyRange = NSRange(body.startIndex..., in: body)
        return multiEndedRegex.matches(in: body, range: bodyRange).compactMap { match in
            Range(match.range(at: 1), in: body).map { (label: String(body[$0]), end: nil) }
        }
    }

    /// A command without what differs between what the agent wrote and a title: the title holds it
    /// as bash prints it again, with other line breaks (spelled `\n`), spaces and semicolons.
    static func bare(_ command: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(command.unicodeScalars.count)
        let scalars = command.unicodeScalars
        var i = scalars.startIndex
        while i < scalars.endIndex {
            let s = scalars[i]
            if s == "\\" {
                let next = scalars.index(after: i)
                if next < scalars.endIndex, scalars[next] == "n" {
                    i = scalars.index(after: next)
                    continue
                }
                i = next
                continue
            }
            if s == ";" || s == "\"" || s == "'" || s.properties.isWhitespace {
                i = scalars.index(after: i)
                continue
            }
            out.append(s)
            i = scalars.index(after: i)
        }
        return String(out)
    }

    private static func trimParensAndAmp(_ bareText: String) -> String {
        var s = bareText[...]
        while s.first == "(" { s = s.dropFirst() }
        while let last = s.last, last == ")" || last == "&" { s = s.dropLast() }
        return String(s)
    }

    /// `command` without a leading `cd dir &&`, which omp leaves out of a title. Nil if it has none.
    private static func withoutCd(_ command: String) -> String? {
        command.range(of: #"^\s*cd\s+(?:"[^"]*"|'[^']*'|\\.|[^\s;&|"'\\])+\s*&&"#, options: .regularExpression)
            .map { String(command[$0.upperBound...]) }
    }

    /// Finds `whole` (a bare command) where the agent sent it to the background: a single "&" follows
    /// ("&&" runs it in the foreground, and so does "&>", which names a file for its output). A quote
    /// or a backslash before the "&" is one that `command` ends in, or the line only mentions the
    /// command.
    private static func inBackground(_ whole: String, command: String) -> NSRegularExpression? {
        let letters = whole.map { NSRegularExpression.escapedPattern(for: String($0)) }
        let tail = command.range(of: #"(?:\\n|[\s;)&\\"'])*$"#, options: .regularExpression)
            .map { command[$0].replacingOccurrences(of: #"\n"#, with: "") } ?? ""
        let close = [(#"""#, #"""#), ("'", "'"), (#"\"#, #"\\"#)].filter { tail.contains($0.0) }.map(\.1).joined()
        // Each character matches in one way only, or a run of continued lines takes for ever.
        let continued = close.contains(#"\"#) ? "" : #"\\\n|"#
        return try? NSRegularExpression(
            pattern: letters.joined(separator: #"(?:\\n|[\s;\\"'])*"#) + #"(?:\\n|"# + continued + #"[\s;)"# + close + #"])*&(?![&>])"#)
    }

    /// Where a title cuts a command depends on the job's label, so only what both hold is compared.
    private static func sameCommand(_ a: String, _ b: String) -> Bool {
        func starts(_ long: String, with cut: String) -> Bool {
            cut.firstIndex(of: "…").map { long.hasPrefix(cut[..<$0]) } ?? false
        }
        return a == b || starts(a, with: b) || starts(b, with: a)
    }

    private static func bareDetail(
        for stepID: String,
        detail: String,
        cache: JobTimelineStartCache
    ) -> String {
        if let known = cache.bareDetails[stepID], known.detail == detail {
            return known.bare
        }
        let computed = bare(detail)
        cache.bareDetails[stepID] = (detail: detail, bare: computed)
        return computed
    }

    private static func startedBy(
        entries: [TranscriptEntry],
        at index: Int,
        firstID: String,
        label: String,
        command: String,
        claimed: [String: [(label: String, command: String)]],
        cache: JobTimelineStartCache
    ) -> (stepID: String, intent: String, tsMs: UInt64)? {
        guard let oldestID = entries.first?.id else { return nil }
        if let known = cache.starts[firstID],
           known.oldestID == oldestID,
           known.command == command {
            if let stepID = known.stepID, let intent = known.intent {
                return (stepID, intent, known.tsMs)
            }
            return nil
        }

        let wholePrefix: String
        if let ellipsis = command.firstIndex(of: "…") {
            wholePrefix = String(command[..<ellipsis])
        } else {
            wholePrefix = command
        }
        let whole = trimParensAndAmp(bare(wholePrefix))

        typealias Candidate = (id: String, intent: String, tsMs: UInt64)
        var wholes: [Candidate] = []
        // Only a title that is not cut says where the command ends. A step that ran it in the
        // foreground, ran a longer one or only mentions it did not start the job.
        let cut = command.contains("…")
        let background = cut || whole.count < minCommand ? nil : inBackground(whole, command: command)

        if whole.count >= minCommand, index > 0 {
            for i in stride(from: index - 1, through: 0, by: -1) {
                let entry = entries[i]
                guard case .step(let step) = entry.kind else { continue }
                let intent = step.intent.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !intent.isEmpty, let detail = step.detail, !detail.isEmpty else { continue }
                let bareStep = bareDetail(for: entry.id, detail: detail, cache: cache)
                guard bareStep.contains(whole) else { continue }
                guard cut || trimParensAndAmp(bareStep) == whole
                    || withoutCd(detail).map({ trimParensAndAmp(bare($0)) }) == whole
                    || background?.firstMatch(in: detail, range: NSRange(detail.startIndex..., in: detail)) != nil
                else { continue }
                wholes.append((entry.id, intent, entry.tsMs))
            }
        }

        // A step that started another job may have started this one too, or not: no guess at an older one.
        let chosen: Candidate?
        if let newest = wholes.first,
           !(claimed[newest.id] ?? []).contains(where: { $0.label != label && sameCommand($0.command, command) }) {
            let rival = wholes.contains { candidate in
                candidate.intent != newest.intent
                    && (newest.tsMs <= candidate.tsMs || newest.tsMs - candidate.tsMs < rivalMs)
            }
            chosen = rival ? nil : newest
        } else {
            chosen = nil
        }

        cache.starts[firstID] = JobTimelineStartCache.CachedStart(
            oldestID: oldestID,
            command: command,
            stepID: chosen?.id,
            intent: chosen?.intent,
            tsMs: chosen?.tsMs ?? 0
        )
        return chosen.map { ($0.id, $0.intent, $0.tsMs) }
    }

    /// True when `entry` closes open job timelines (a reply, a prompt, or any other row that is no
    /// note, work, plan or quiet turn end).
    static func endsOpenTimelines(_ entry: TranscriptEntry) -> Bool {
        switch entry.kind {
        case .thinking, .step, .note, .plan, .unknown:
            return false
        case .reply(let text, _):
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .turnEnd(let status, _):
            return status != .done
        case .topicSuggestion(let suggestion):
            return suggestion.state != .unknown
        case .user, .ask, .summary, .relay:
            return true
        }
    }

    /// Groups background job reports and endings into timelines. A job's reports share one timeline
    /// until the chat says something else: a report after that begins a new one below it. Work, a
    /// plan and other notes in between do not end it.
    public static func timelines(
        entries: [TranscriptEntry],
        working: Bool,
        startCache: JobTimelineStartCache = JobTimelineStartCache()
    ) -> JobTimelinesResult {
        var rows: [JobTimelineRow] = []
        // The rows each note begins, by their place in `rows`.
        var begun: [String: [Int]] = [:]
        var open: [String: (row: Int, command: String, ended: Bool)] = [:]
        /// The jobs a step started, by its id: it can start several, each with a command of its own.
        var claimed: [String: [(label: String, command: String)]] = [:]
        // The step of each job that has not ended: no later step can have started it.
        var started: [String: (command: String, step: (stepID: String, intent: String, tsMs: UInt64)?)] = [:]
        var held = Set<String>()

        for (index, entry) in entries.enumerated() {
            if case .note(let note) = entry.kind {
                let reports = reported(note: note)
                for (place, report) in reports.enumerated() {
                    let line = JobTimelineReport(
                        id: place == 0 ? entry.id : "\(entry.id)/\(place)", tsMs: entry.tsMs, note: report.note)
                    // A report can be the last word: a supervised process that ended just after it.
                    let endMs = report.ended ? entry.tsMs : nil
                    let known = started[report.label]
                    if report.ended { started[report.label] = nil }
                    if let job = open[report.label], job.command == report.command {
                        rows[job.row].reports.append(line)
                        rows[job.row].endMs = endMs
                        open[report.label]?.ended = report.ended
                        continue
                    }
                    let start: (stepID: String, intent: String, tsMs: UInt64)?
                    if let known, known.command == report.command {
                        start = known.step
                    } else {
                        start = startedBy(
                            entries: entries,
                            at: index,
                            firstID: line.id,
                            label: report.label,
                            command: report.command,
                            claimed: claimed,
                            cache: startCache
                        )
                    }
                    if let start {
                        claimed[start.stepID, default: []].append((label: report.label, command: report.command))
                    }
                    if !report.ended { started[report.label] = (command: report.command, step: start) }
                    begun[entry.id, default: []].append(rows.count)
                    open[report.label] = (row: rows.count, command: report.command, ended: report.ended)
                    rows.append(JobTimelineRow(
                        id: line.id, name: start?.intent ?? report.label, reports: [line], startMs: start?.tsMs ?? 0,
                        endMs: endMs))
                }
                if !reports.isEmpty {
                    if begun[entry.id] == nil { held.insert(entry.id) }
                    continue
                }
                let ended = endings(note: note)
                var told = 0
                for (place, ending) in ended.enumerated() {
                    started[ending.label] = nil
                    guard let job = open.removeValue(forKey: ending.label) else { continue }
                    rows[job.row].endMs = entry.tsMs
                    if let end = ending.end {
                        rows[job.row].end = JobTimelineReport(
                            id: place == 0 ? entry.id : "\(entry.id)/\(place)", tsMs: entry.tsMs, note: end)
                        told += 1
                    }
                }
                // The timelines say all of it, or the note stays: it also tells of a job without one.
                if told > 0, told == ended.count { held.insert(entry.id) }
                continue
            }
            if endsOpenTimelines(entry) {
                open.removeAll()
            }
        }

        if working {
            for job in open.values { rows[job.row].running = !job.ended }
        }

        if !startCache.starts.isEmpty {
            let liveIDs = Set(rows.map(\.id))
            startCache.starts = startCache.starts.filter { liveIDs.contains($0.key) }
        }
        if startCache.bareDetails.count > entries.count + 64 {
            let liveEntryIDs = Set(entries.map(\.id))
            startCache.bareDetails = startCache.bareDetails.filter { liveEntryIDs.contains($0.key) }
        }

        let remaining = held.isEmpty ? entries : entries.filter { !held.contains($0.id) }
        return JobTimelinesResult(rows: begun.mapValues { $0.map { rows[$0] } }, entries: remaining)
    }

    /// True when a work row holds nothing but `wait` steps that began by `until` and did not fail,
    /// and is not live.
    static func isWaitOnlyWork(_ work: TranscriptWork, until: UInt64) -> Bool {
        !work.live && work.thoughts.isEmpty && !work.steps.isEmpty
            && work.steps.allSatisfy { $0.tool == "wait" && $0.tsMs <= until && $0.status != .error }
    }

    /// Removes work rows that only say the agent waited while the jobs above ran (until the next
    /// row that ends their timelines), unless `showDetails` is on.
    public static func filteringWaitWork<Row>(
        _ rows: [Row],
        showDetails: Bool,
        classify: (Row) -> JobTimelineRowKind
    ) -> [Row] {
        guard !showDetails else { return rows }
        var out: [Row] = []
        out.reserveCapacity(rows.count)
        var until: UInt64?
        for row in rows {
            switch classify(row) {
            case .job(let job):
                until = max(until ?? 0, job.endMs ?? .max)
                out.append(row)
            case .work(let work):
                if let until, isWaitOnlyWork(work, until: until) { continue }
                out.append(row)
            case .passing:
                out.append(row)
            case .other:
                until = nil
                out.append(row)
            }
        }
        return out
    }

    /// A report in one line: the newest non-empty line the job wrote (capped at 300 characters).
    public static func reportLine(for note: TranscriptNote) -> String {
        let last = note.body
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { !$0.isEmpty && trailerRegex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) == nil }
        guard let last else { return "New output" }
        return String(last.prefix(300))
    }

    /// The reports a timeline shows, and how many it folds between the first and the latest: a job
    /// that ended needs only its last. Never folds a single report.
    public static func shownReports(for row: JobTimelineRow) -> ShownJobReports {
        let reports = row.reports
        let latest = row.end != nil ? 1 : 3
        if reports.count <= latest + 2 {
            return ShownJobReports(before: reports, folded: [], after: [])
        }
        return ShownJobReports(
            before: Array(reports.prefix(1)),
            folded: Array(reports[1..<(reports.count - latest)]),
            after: Array(reports.suffix(latest))
        )
    }

    /// What stands after the job's name (`"running for 9 min"`, `"took 14 min"`, `"running"`, or `""`).
    public static func since(
        for row: JobTimelineRow,
        nowMs: UInt64 = UInt64(max(Date().timeIntervalSince1970 * 1000, 0))
    ) -> String {
        let last = (row.end ?? row.reports.last)?.tsMs ?? 0
        let until = row.running ? max(last, nowMs) : last
        let took = (row.startMs > 0 && until > row.startMs)
            ? TranscriptDuration.format(ms: until - row.startMs)
            : ""
        if row.end != nil {
            return took.isEmpty ? "" : "took \(took)"
        }
        guard row.running else { return "" }
        return took.isEmpty ? "running" : "running for \(took)"
    }

    /// Label and mark for the ending line in a timeline rail.
    public static func endLine(for note: TranscriptNote) -> JobTimelineEndLine {
        let words = AgentMessages.jobWords(for: note)
        return JobTimelineEndLine(
            text: words.ending.prefix(1).uppercased() + words.ending.dropFirst(), state: words.state, sheetTitle: words.text)
    }
}
