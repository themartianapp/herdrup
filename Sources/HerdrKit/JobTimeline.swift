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

    /// Stable key for tracking whether this timeline's folded middle reports are open.
    public var foldKey: String { "job-fold:\(id)" }

    /// Every entry id absorbed by this timeline (all reports plus its end note if any).
    public var joinedIDs: [String] {
        var ids = reports.map(\.id)
        if let end { ids.append(end.id) }
        return ids
    }

    /// True when the folded middle reports of this timeline are expanded in `expanded`.
    public func isFoldOpen(in expanded: Set<String>) -> Bool {
        expanded.contains(foldKey)
    }

    /// Sets whether the folded middle reports of this timeline are expanded in `expanded`.
    public func setFoldOpen(_ open: Bool, in expanded: inout Set<String>) {
        if open {
            expanded.insert(foldKey)
        } else {
            expanded.remove(foldKey)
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
/// poll does not scan all earlier steps again. A step not found is looked for again only once an
/// older page arrives and changes the oldest entry id.
public final class JobTimelineStartCache {
    fileprivate struct CachedStart {
        let oldestID: String
        let command: String
        let intent: String?
        let tsMs: UInt64
    }

    fileprivate var starts: [String: CachedStart] = [:]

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
    private static let commandSplitRegex = try! NSRegularExpression(
        pattern: #"\\n|\n|…"#,
        options: []
    )
    private static let leadingParenSpaceRegex = try! NSRegularExpression(
        pattern: #"^[\s(]+"#,
        options: []
    )
    private static let trailingParenSpaceRegex = try! NSRegularExpression(
        pattern: #"[\s)]+$"#,
        options: []
    )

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

    /// The labels of the jobs an `async_result` ending note is about.
    public static func endedLabels(note: TranscriptNote) -> [String] {
        guard note.source == .asyncResult else { return [] }
        let title = note.title
        let titleRange = NSRange(title.startIndex..., in: title)
        if let match = singleEndedRegex.firstMatch(in: title, range: titleRange),
           let labelRange = Range(match.range(at: 1), in: title) {
            return [String(title[labelRange])]
        }
        let body = note.body
        let bodyRange = NSRange(body.startIndex..., in: body)
        return multiEndedRegex.matches(in: body, range: bodyRange).compactMap { match in
            Range(match.range(at: 1), in: body).map { String(body[$0]) }
        }
    }

    /// Extracts the searchable command prefix from a report title's command snippet.
    static func commandNeedle(from command: String) -> String {
        let range = NSRange(command.startIndex..., in: command)
        let firstLine: String
        if let split = commandSplitRegex.firstMatch(in: command, range: range),
           let splitRange = Range(split.range, in: command) {
            firstLine = String(command[..<splitRange.lowerBound])
        } else {
            firstLine = command
        }
        var line = replace(leadingParenSpaceRegex, in: firstLine, with: "")
        line = replace(trailingParenSpaceRegex, in: line, with: "")
        return line
    }

    private static func startedBy(
        entries: [TranscriptEntry],
        at index: Int,
        firstID: String,
        command: String,
        cache: JobTimelineStartCache
    ) -> (intent: String, tsMs: UInt64)? {
        guard let oldestID = entries.first?.id else { return nil }
        if let known = cache.starts[firstID],
           known.command == command,
           (known.intent != nil || known.oldestID == oldestID) {
            return known.intent.map { ($0, known.tsMs) }
        }
        let needle = commandNeedle(from: command)
        var found: (intent: String, tsMs: UInt64)?
        if needle.count >= 12, index > 0 {
            for i in stride(from: index - 1, through: 0, by: -1) {
                let entry = entries[i]
                if case .step(let step) = entry.kind {
                    let intent = step.intent.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !intent.isEmpty, let detail = step.detail, detail.contains(needle) {
                        found = (intent, entry.tsMs)
                        break
                    }
                }
            }
        }
        cache.starts[firstID] = JobTimelineStartCache.CachedStart(
            oldestID: oldestID,
            command: command,
            intent: found?.intent,
            tsMs: found?.tsMs ?? 0
        )
        return found
    }

    /// True when `entry` closes open job timelines (a reply, a prompt, or any other row that is no
    /// note, work, plan or quiet turn end).
    private static func endsOpenTimelines(_ entry: TranscriptEntry) -> Bool {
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
        var held = Set<String>()

        for (index, entry) in entries.enumerated() {
            if case .note(let note) = entry.kind {
                let reports = reported(note: note)
                for (place, report) in reports.enumerated() {
                    let line = JobTimelineReport(
                        id: place == 0 ? entry.id : "\(entry.id)/\(place)", tsMs: entry.tsMs, note: report.note)
                    // A supervised process has no ending note of its own: its last report says it.
                    let endMs = report.ended ? entry.tsMs : nil
                    if let job = open[report.label], job.command == report.command {
                        rows[job.row].reports.append(line)
                        rows[job.row].endMs = endMs
                        open[report.label]?.ended = report.ended
                        continue
                    }
                    let start = startedBy(
                        entries: entries, at: index, firstID: line.id, command: report.command, cache: startCache)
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
                let ended = endedLabels(note: note)
                for label in ended {
                    guard let job = open.removeValue(forKey: label) else { continue }
                    rows[job.row].endMs = entry.tsMs
                    if ended.count == 1 {
                        rows[job.row].end = JobTimelineReport(id: entry.id, tsMs: entry.tsMs, note: note)
                        held.insert(entry.id)
                    }
                }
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
    public static func since(for row: JobTimelineRow) -> String {
        let until = (row.end ?? row.reports.last)?.tsMs ?? 0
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

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
