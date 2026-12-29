import Foundation

// What a background job reports while it runs, as one timeline in the chat (owner 2026-12-29):
// omp writes a note (`source: "other"`, title `Background job LABEL (COMMAND…`) for every new
// matching line of a job that still runs, and a note (`source: "async_result"`) when it ends.
// Pure model in HerdrKit so it is unit-tested on Linux.

/// One report or ending note inside a job timeline.
public struct JobTimelineReport: Sendable, Equatable, Identifiable {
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
    public var running: Bool

    public init(
        id: String,
        name: String,
        reports: [JobTimelineReport],
        end: JobTimelineReport? = nil,
        startMs: UInt64 = 0,
        running: Bool = false
    ) {
        self.id = id
        self.name = name
        self.reports = reports
        self.end = end
        self.startMs = startMs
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
    /// Each timeline keyed by its first report's entry id, whose place in the chat it takes.
    public let rows: [String: JobTimelineRow]
    /// The entries without the later reports and single-job endings absorbed into a timeline.
    public let entries: [TranscriptEntry]

    public init(rows: [String: JobTimelineRow], entries: [TranscriptEntry]) {
        self.rows = rows
        self.entries = entries
    }
}

/// Classification of a chat row for hiding wait-only work under a timeline.
public enum JobTimelineRowKind {
    case job
    case work(TranscriptWork)
    case note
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
        pattern: #"^Supervised process (\S+) (?:is still running|has since ended)\b"#,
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
    private static let hasSinceEndedRegex = try! NSRegularExpression(
        pattern: #" has since ended\b"#,
        options: []
    )
    private static let commandSplitRegex = try! NSRegularExpression(
        pattern: #"\\n|\n|…"#,
        options: []
    )
    private static let leadingParenSpaceRegex = try! NSRegularExpression(
        pattern: #"^[\s(]+"#,
        options: []
    )
    private static let trailingStatusRegex = try! NSRegularExpression(
        pattern: #"\) (?:is still running|has since ended)\b.*$"#,
        options: []
    )
    private static let trailingParenSpaceRegex = try! NSRegularExpression(
        pattern: #"[\s)]+$"#,
        options: []
    )

    /// omp's label of the job a report note is about, and its command as far as the title holds it.
    public static func reported(note: TranscriptNote) -> (label: String, command: String)? {
        guard note.source == .other else { return nil }
        let title = note.title
        let range = NSRange(title.startIndex..., in: title)
        if let match = jobReportRegex.firstMatch(in: title, range: range),
           let labelRange = Range(match.range(at: 1), in: title),
           let commandRange = Range(match.range(at: 2), in: title) {
            return (String(title[labelRange]), String(title[commandRange]))
        }
        if let match = supervisedProcessRegex.firstMatch(in: title, range: range),
           let labelRange = Range(match.range(at: 1), in: title) {
            return (String(title[labelRange]), "")
        }
        return nil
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
        line = replace(trailingStatusRegex, in: line, with: "")
        line = replace(trailingParenSpaceRegex, in: line, with: "")
        return line
    }

    private static func startedBy(
        entries: [TranscriptEntry],
        at index: Int,
        command: String,
        cache: JobTimelineStartCache
    ) -> (intent: String, tsMs: UInt64)? {
        guard let oldestID = entries.first?.id else { return nil }
        let firstID = entries[index].id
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

    /// True when `entry` closes open job timelines (a reply, a prompt, or any non-note, non-work,
    /// non-quiet-turn-end row).
    private static func endsOpenTimelines(_ entry: TranscriptEntry) -> Bool {
        switch entry.kind {
        case .thinking, .step, .note, .unknown:
            return false
        case .reply(let text, _):
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .turnEnd(let status, _):
            return status != .done
        case .topicSuggestion(let suggestion):
            return suggestion.state != .unknown
        case .user, .plan, .ask, .summary, .relay:
            return true
        }
    }

    /// Groups background job reports and endings into timelines. A job's reports share one timeline
    /// until the chat says something else: a report after that begins a new one below it. Work and
    /// other notes in between do not end it.
    public static func timelines(
        entries: [TranscriptEntry],
        working: Bool,
        startCache: JobTimelineStartCache = JobTimelineStartCache()
    ) -> JobTimelinesResult {
        var rows: [String: JobTimelineRow] = [:]
        var open: [String: (rowID: String, command: String)] = [:]
        var held = Set<String>()

        for (index, entry) in entries.enumerated() {
            if case .note(let note) = entry.kind {
                if let report = reported(note: note) {
                    if let last = open[report.label],
                       var existing = rows[last.rowID],
                       existing.end == nil,
                       last.command == report.command {
                        existing.reports.append(JobTimelineReport(id: entry.id, tsMs: entry.tsMs, note: note))
                        rows[last.rowID] = existing
                        held.insert(entry.id)
                        continue
                    }
                    let start = startedBy(entries: entries, at: index, command: report.command, cache: startCache)
                    let name = start?.intent ?? report.label
                    let row = JobTimelineRow(
                        id: entry.id,
                        name: name,
                        reports: [JobTimelineReport(id: entry.id, tsMs: entry.tsMs, note: note)],
                        end: nil,
                        startMs: start?.tsMs ?? 0,
                        running: false
                    )
                    rows[entry.id] = row
                    open[report.label] = (rowID: entry.id, command: report.command)
                    continue
                }
                let ended = endedLabels(note: note)
                if ended.count == 1,
                   let openEntry = open[ended[0]],
                   var row = rows[openEntry.rowID],
                   row.end == nil {
                    row.end = JobTimelineReport(id: entry.id, tsMs: entry.tsMs, note: note)
                    rows[openEntry.rowID] = row
                    held.insert(entry.id)
                }
                for label in ended {
                    open.removeValue(forKey: label)
                }
                continue
            }
            if endsOpenTimelines(entry) {
                open.removeAll()
            }
        }

        if working {
            for (_, openEntry) in open {
                guard var row = rows[openEntry.rowID],
                      let lastTitle = row.reports.last?.note.title else { continue }
                let range = NSRange(lastTitle.startIndex..., in: lastTitle)
                row.running = hasSinceEndedRegex.firstMatch(in: lastTitle, range: range) == nil
                rows[openEntry.rowID] = row
            }
        }

        if !startCache.starts.isEmpty {
            let liveIDs = Set(rows.keys)
            startCache.starts = startCache.starts.filter { liveIDs.contains($0.key) }
        }

        let remaining = held.isEmpty ? entries : entries.filter { !held.contains($0.id) }
        return JobTimelinesResult(rows: rows, entries: remaining)
    }

    /// True when a work row holds nothing but non-failed `wait` steps and is not live.
    public static func isWaitOnlyWork(_ work: TranscriptWork) -> Bool {
        !work.live && !work.steps.isEmpty && work.steps.allSatisfy { $0.tool == "wait" && $0.status != .error }
    }

    /// Removes wait-only work rows that stand under a job timeline (until the next row that ends
    /// it), unless `showDetails` is on.
    public static func filteringWaitWork<Row>(
        _ rows: [Row],
        showDetails: Bool,
        classify: (Row) -> JobTimelineRowKind
    ) -> [Row] {
        guard !showDetails else { return rows }
        var out: [Row] = []
        out.reserveCapacity(rows.count)
        var below = false
        for row in rows {
            switch classify(row) {
            case .job:
                below = true
                out.append(row)
            case .work(let work):
                if below, isWaitOnlyWork(work) { continue }
                out.append(row)
            case .note:
                out.append(row)
            case .other:
                below = false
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
            .last { !$0.isEmpty }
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
        let prefix = "Background job "
        let stripped = words.text.hasPrefix(prefix) ? String(words.text.dropFirst(prefix.count)) : words.text
        let text: String
        if let first = stripped.first {
            text = first.uppercased() + stripped.dropFirst()
        } else {
            text = stripped
        }
        return JobTimelineEndLine(text: text, state: words.state, sheetTitle: words.text)
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
