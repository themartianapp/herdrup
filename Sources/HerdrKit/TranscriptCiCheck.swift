import Foundation

/// Semantic dot tone for CI check and job rows, mapped 1:1 to `StatusDot.Status` in the UI
/// without pulling SwiftUI into `HerdrKit`.
public enum TranscriptCiTone: String, Sendable, Equatable {
    case idle, working, waiting, done, died
}

/// Whether a CI check card tracks a pull request's commit check-runs or a standalone GitHub
/// Actions workflow run (`herdr#748`). Unrecognized future kinds decode as `.unknown`.
public enum TranscriptCiCheckKind: String, Decodable, Sendable, Equatable {
    case pullRequest = "pull_request"
    case workflowRun = "workflow_run"
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TranscriptCiCheckKind(rawValue: raw) ?? .unknown
    }
}

/// Rolled-up or per-job CI check status (`herdr#748`). Unrecognized future statuses decode as
/// `.unknown`.
public enum TranscriptCiCheckStatus: String, Decodable, Sendable, Equatable {
    case queued, running, passed, failed, cancelled, unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TranscriptCiCheckStatus(rawValue: raw) ?? .unknown
    }

    /// Queued or running targets appear in the active section with a ticking elapsed timer.
    public var isActive: Bool {
        switch self {
        case .queued, .running: return true
        case .passed, .failed, .cancelled, .unknown: return false
        }
    }

    /// Passed, failed, cancelled, or unknown targets fold below into the finished disclosure row.
    public var isFinished: Bool { !isActive }

    public var label: String {
        switch self {
        case .queued: return "queued"
        case .running: return "running"
        case .passed: return "passed"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        case .unknown: return "status unknown"
        }
    }

    public var tone: TranscriptCiTone {
        switch self {
        case .queued, .cancelled, .unknown: return .idle
        case .running: return .working
        case .passed: return .done
        case .failed: return .died
        }
    }
}

/// One individual check-run on a PR head commit or one job in a GitHub Actions workflow run
/// (`herdr#748`).
public struct TranscriptCiJob: Decodable, Sendable, Equatable {
    public let name: String
    public let status: TranscriptCiCheckStatus
    public let conclusion: String?
    public let startedMs: UInt64?
    public let completedMs: UInt64?
    public let url: String?
    /// Active or failed step name, or check-run output title (at most 160 chars on wire).
    public let detail: String?

    public init(name: String, status: TranscriptCiCheckStatus, conclusion: String? = nil,
                startedMs: UInt64? = nil, completedMs: UInt64? = nil,
                url: String? = nil, detail: String? = nil) {
        self.name = name
        self.status = status
        self.conclusion = conclusion
        self.startedMs = startedMs
        self.completedMs = completedMs
        self.url = url
        self.detail = detail
    }

    enum CodingKeys: String, CodingKey {
        case name, status, conclusion, url, detail
        case startedMs = "started_ms"
        case completedMs = "completed_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            name: try c.decode(String.self, forKey: .name),
            status: try c.decodeIfPresent(String.self, forKey: .status)
                .flatMap(TranscriptCiCheckStatus.init(rawValue:)) ?? .unknown,
            conclusion: try c.decodeIfPresent(String.self, forKey: .conclusion),
            startedMs: try c.decodeIfPresent(UInt64.self, forKey: .startedMs),
            completedMs: try c.decodeIfPresent(UInt64.self, forKey: .completedMs),
            url: try c.decodeIfPresent(String.self, forKey: .url),
            detail: try c.decodeIfPresent(String.self, forKey: .detail)
        )
    }
}

/// CI / check summary for a PR or GitHub Actions workflow run referenced in the agent's tool
/// calls (owner only, `herdr#748`).
public struct TranscriptCiCheck: Decodable, Sendable, Equatable, Identifiable {
    /// Canonical key: `"pr:owner/repo#N"` or `"run:owner/repo/ID"`.
    public let id: String
    public let kind: TranscriptCiCheckKind
    /// `"owner/repo"`.
    public let repo: String
    public let pullRequest: UInt64?
    public let runID: UInt64?
    public let title: String?
    public let branch: String?
    public let headSHA: String?
    /// `"open"`, `"merged"`, `"closed"`, or `"draft"` (pull requests only).
    public let prState: String?
    public let url: String?
    public let status: TranscriptCiCheckStatus
    public let passed: UInt32
    public let failed: UInt32
    public let running: UInt32
    public let skipped: UInt32
    public let total: UInt32
    /// Last transcript mention or check update time (epoch ms).
    public let updatedMs: UInt64
    /// Last time GitHub confirmed this snapshot (epoch ms).
    public let fetchedMs: UInt64?
    /// True when polling is paused due to the GitHub rate-limit reserve floor.
    public let rateLimited: Bool
    /// Individual check-runs or workflow jobs, sorted failed -> running -> queued -> passed ->
    /// skipped, capped at 40 entries on the server.
    public let jobs: [TranscriptCiJob]

    public var isActive: Bool { status.isActive }
    public var isFinished: Bool { status.isFinished }

    /// Stable timestamp anchor for ticking elapsed time on an active target: the earliest
    /// non-zero job start time when present, otherwise `updatedMs` when non-zero.
    public var elapsedAnchorMs: UInt64? {
        if let earliest = jobs.compactMap(\.startedMs).filter({ $0 > 0 }).min() {
            return earliest
        }
        return updatedMs > 0 ? updatedMs : nil
    }

    /// Short repository name (`"owner/herdr"` -> `"herdr"`).
    public var shortRepo: String {
        let trimmed = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed.split(separator: "/").filter { !$0.isEmpty }
        return parts.last.map(String.init) ?? trimmed
    }

    /// Abbreviated 7-character commit SHA when `headSHA` is present and non-empty.
    public var shortSHA: String? {
        guard let raw = headSHA?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return String(raw.prefix(7))
    }

    public init(id: String, kind: TranscriptCiCheckKind, repo: String,
                pullRequest: UInt64? = nil, runID: UInt64? = nil, title: String? = nil,
                branch: String? = nil, headSHA: String? = nil, prState: String? = nil,
                url: String? = nil, status: TranscriptCiCheckStatus,
                passed: UInt32 = 0, failed: UInt32 = 0, running: UInt32 = 0,
                skipped: UInt32 = 0, total: UInt32 = 0,
                updatedMs: UInt64 = 0, fetchedMs: UInt64? = nil,
                rateLimited: Bool = false, jobs: [TranscriptCiJob] = []) {
        self.id = id
        self.kind = kind
        self.repo = repo
        self.pullRequest = pullRequest
        self.runID = runID
        self.title = title
        self.branch = branch
        self.headSHA = headSHA
        self.prState = prState
        self.url = url
        self.status = status
        self.passed = passed
        self.failed = failed
        self.running = running
        self.skipped = skipped
        self.total = total
        self.updatedMs = updatedMs
        self.fetchedMs = fetchedMs
        self.rateLimited = rateLimited
        self.jobs = jobs
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, repo, title, branch, url, status, passed, failed, running, skipped, total, jobs
        case pullRequest = "pull_request"
        case runID = "run_id"
        case headSHA = "head_sha"
        case prState = "pr_state"
        case updatedMs = "updated_ms"
        case fetchedMs = "fetched_ms"
        case rateLimited = "rate_limited"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            kind: try c.decodeIfPresent(String.self, forKey: .kind)
                .flatMap(TranscriptCiCheckKind.init(rawValue:)) ?? .unknown,
            repo: try c.decode(String.self, forKey: .repo),
            pullRequest: try c.decodeIfPresent(UInt64.self, forKey: .pullRequest),
            runID: try c.decodeIfPresent(UInt64.self, forKey: .runID),
            title: try c.decodeIfPresent(String.self, forKey: .title),
            branch: try c.decodeIfPresent(String.self, forKey: .branch),
            headSHA: try c.decodeIfPresent(String.self, forKey: .headSHA),
            prState: try c.decodeIfPresent(String.self, forKey: .prState),
            url: try c.decodeIfPresent(String.self, forKey: .url),
            status: try c.decodeIfPresent(String.self, forKey: .status)
                .flatMap(TranscriptCiCheckStatus.init(rawValue:)) ?? .unknown,
            passed: try c.decodeIfPresent(UInt32.self, forKey: .passed) ?? 0,
            failed: try c.decodeIfPresent(UInt32.self, forKey: .failed) ?? 0,
            running: try c.decodeIfPresent(UInt32.self, forKey: .running) ?? 0,
            skipped: try c.decodeIfPresent(UInt32.self, forKey: .skipped) ?? 0,
            total: try c.decodeIfPresent(UInt32.self, forKey: .total) ?? 0,
            updatedMs: try c.decodeIfPresent(UInt64.self, forKey: .updatedMs) ?? 0,
            fetchedMs: try c.decodeIfPresent(UInt64.self, forKey: .fetchedMs),
            rateLimited: try c.decodeIfPresent(Bool.self, forKey: .rateLimited) ?? false,
            jobs: try c.decodeIfPresent([TranscriptCiJob].self, forKey: .jobs) ?? []
        )
    }
}

// MARK: - URL safety & guest policy

/// Strict external-link validator for CI check and job URLs.
/// Allows ONLY `https://github.com/<non-empty-path>` with no credentials, no explicit port,
/// no backslashes, and no whitespace or control characters.
public enum TranscriptCiURL {
    public static func validated(_ raw: String?) -> URL? {
        guard let raw, !raw.isEmpty else { return nil }
        for scalar in raw.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F || scalar == "\\" || scalar.properties.isWhitespace {
                return nil
            }
        }
        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "github.com",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.path.hasPrefix("/"),
              components.path.count > 1,
              let url = components.url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com",
              url.user == nil,
              url.password == nil,
              url.port == nil,
              url.absoluteString.lowercased().hasPrefix("https://github.com/")
        else {
            return nil
        }
        return url
    }
}

/// Access policy ensuring guest viewers never see owner-only detail sheets or external links.
public enum TranscriptCiAccessPolicy {
    public static func canOpenDetail(isGuest: Bool) -> Bool { !isGuest }

    public static func externalURL(for rawURL: String?, isGuest: Bool) -> URL? {
        guard !isGuest else { return nil }
        return TranscriptCiURL.validated(rawURL)
    }
}

// MARK: - Presentation & formatting

/// Duration formatter matching `ChatDay.duration(ms:)` so CI check timers match subagent and
/// gitmoot review rows identically.
public enum TranscriptCiDuration {
    public static func format(ms: UInt64) -> String {
        let seconds = ms / 1000
        if seconds < 60 { return "\(max(seconds, 1)) s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
    }
}

/// Counts for the CI Checks card header and finished-targets disclosure row.
public struct TranscriptCiCheckCounts: Equatable, Sendable {
    public let running: Int
    public let queued: Int
    public let passed: Int
    public let failed: Int
    public let cancelled: Int
    public let unknown: Int

    public var active: Int { running + queued }
    public var finished: Int { passed + failed + cancelled + unknown }

    public init(_ checks: [TranscriptCiCheck]) {
        var running = 0
        var queued = 0
        var passed = 0
        var failed = 0
        var cancelled = 0
        var unknown = 0
        for check in checks {
            switch check.status {
            case .running: running += 1
            case .queued: queued += 1
            case .passed: passed += 1
            case .failed: failed += 1
            case .cancelled: cancelled += 1
            case .unknown: unknown += 1
            }
        }
        self.running = running
        self.queued = queued
        self.passed = passed
        self.failed = failed
        self.cancelled = cancelled
        self.unknown = unknown
    }

    /// Summary shown after `CI CHECKS · ` in the card header.
    public var headerSummary: String {
        if active > 0 {
            let parts = [
                running > 0 ? "\(running) running" : nil,
                queued > 0 ? "\(queued) queued" : nil,
            ].compactMap { $0 }
            return parts.joined(separator: " · ")
        }
        let parts = [
            failed > 0 ? "\(failed) failed" : nil,
            passed > 0 ? "\(passed) passed" : nil,
            cancelled > 0 ? "\(cancelled) cancelled" : nil,
            unknown > 0 ? "\(unknown) unknown" : nil,
        ].compactMap { $0 }
        return parts.isEmpty ? "0 checks" : parts.joined(separator: " · ")
    }

    /// Disclosure row label for finished targets folded below active ones.
    public var finishedDisclosureLabel: String {
        if failed > 0 {
            return "\(finished) finished · \(failed) failed"
        }
        return "\(finished) finished"
    }
}

/// Partitioned card state for `ChatView.ciChecksCard`: active targets first, finished targets
/// folded below, with header text and VoiceOver labels computed purely in `HerdrKit`.
public struct TranscriptCiCardModel: Equatable, Sendable {
    public let active: [TranscriptCiCheck]
    public let finished: [TranscriptCiCheck]
    public let counts: TranscriptCiCheckCounts

    public init(_ checks: [TranscriptCiCheck]) {
        self.active = checks.filter(\.isActive)
        self.finished = checks.filter(\.isFinished)
        self.counts = TranscriptCiCheckCounts(checks)
    }

    public var headerTitle: String {
        "CI CHECKS · \(counts.headerSummary.uppercased())"
    }

    public var accessibilityHeaderLabel: String {
        "CI checks, \(counts.headerSummary.replacingOccurrences(of: " · ", with: ", "))"
    }
}

/// One individual check-run row inside the CI check detail sheet.
public struct TranscriptCiJobRow: Equatable, Sendable, Identifiable {
    public let id: String
    public let job: TranscriptCiJob
    public let tone: TranscriptCiTone
    public let statusLabel: String
    public let detail: String?

    /// Builds rows with deterministic, collision-free IDs that remain stable across status
    /// reorders when job names are unique and disambiguate duplicate names cleanly.
    public static func rows(for jobs: [TranscriptCiJob]) -> [TranscriptCiJobRow] {
        var seen: [String: Int] = [:]
        return jobs.map { job in
            let count = (seen[job.name] ?? 0) + 1
            seen[job.name] = count
            let rowID = count == 1 ? job.name : "\(job.name)#\(count)"
            let trimmedDetail = job.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            return TranscriptCiJobRow(
                id: rowID,
                job: job,
                tone: job.status.tone,
                statusLabel: Self.humanStatusLabel(status: job.status, conclusion: job.conclusion),
                detail: (trimmedDetail?.isEmpty == false) ? trimmedDetail : nil
            )
        }
    }

    /// Elapsed or completed duration for this check run.
    public func durationText(nowMs: UInt64? = nil) -> String? {
        guard let started = job.startedMs, started > 0 else { return nil }
        if let completed = job.completedMs, completed >= started {
            return TranscriptCiDuration.format(ms: completed - started)
        }
        if job.status.isActive, let nowMs, nowMs > started {
            return TranscriptCiDuration.format(ms: nowMs - started)
        }
        return nil
    }

    /// Combined status and optional duration line (`"failed · 2 min"`, `"running · 45 s"`).
    public func subtitle(nowMs: UInt64? = nil) -> String {
        let parts = [statusLabel, durationText(nowMs: nowMs)].compactMap { $0 }
        return parts.joined(separator: " · ")
    }

    /// Validated GitHub URL for this job, or `nil` for guest viewers or invalid/non-GitHub URLs.
    public func externalURL(isGuest: Bool) -> URL? {
        TranscriptCiAccessPolicy.externalURL(for: job.url, isGuest: isGuest)
    }

    public func spokenLabel(nowMs: UInt64? = nil, isGuest: Bool) -> String {
        var parts = [job.name, statusLabel]
        if let duration = durationText(nowMs: nowMs) { parts.append(duration) }
        if let detail { parts.append(detail) }
        if externalURL(isGuest: isGuest) != nil { parts.append("GitHub link") }
        return parts.joined(separator: ", ")
    }

    private static func humanStatusLabel(status: TranscriptCiCheckStatus, conclusion: String?) -> String {
        guard let raw = conclusion?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else {
            return status.label
        }
        switch raw {
        case "success": return "passed"
        case "failure": return "failed"
        case "cancelled", "canceled": return "cancelled"
        case "skipped": return "skipped"
        case "neutral": return "neutral"
        case "timed_out": return "timed out"
        case "action_required": return "action required"
        case "stale": return "stale"
        case "startup_failure": return "startup failure"
        default:
            return raw.replacingOccurrences(of: "_", with: " ")
        }
    }
}

/// Resolution result for an open CI check detail sheet across live transcript refreshes.
public struct TranscriptCiLiveResolution: Equatable, Sendable {
    public let check: TranscriptCiCheck
    /// True when the check is still present in the latest transcript snapshot.
    public let isLive: Bool
}

/// Pure presentation helpers for CI check rows and the live-updating detail sheet.
public enum TranscriptCiCheckPresentation {
    /// `PR #748 · herdr` for pull requests, `<title> · herdr` or `Run #123 · herdr` for workflow
    /// runs, falling back cleanly when optional fields are absent.
    public static func rowTitle(for check: TranscriptCiCheck) -> String {
        let repo = check.shortRepo
        let title = nonEmpty(check.title)
        switch check.kind {
        case .pullRequest:
            if let pr = check.pullRequest {
                return joinNonEmpty(["PR #\(pr)", repo])
            }
            return joinNonEmpty([title, repo]).isEmpty ? check.id : joinNonEmpty([title, repo])
        case .workflowRun:
            if let title {
                return joinNonEmpty([title, repo])
            }
            if let runID = check.runID {
                return joinNonEmpty(["Run #\(runID)", repo])
            }
            return repo.isEmpty ? check.id : repo
        case .unknown:
            if let pr = check.pullRequest {
                return joinNonEmpty(["PR #\(pr)", repo])
            }
            if let title {
                return joinNonEmpty([title, repo])
            }
            return repo.isEmpty ? check.id : repo
        }
    }

    /// Compact check-count summary (e.g. `"2/3 passed · 1 running"`, `"1 failed · 1/2 passed"`).
    public static func countsSummary(for check: TranscriptCiCheck) -> String? {
        guard check.total > 0 else { return nil }
        var parts: [String] = []
        if check.failed > 0 { parts.append("\(check.failed) failed") }
        if check.running > 0 { parts.append("\(check.running) running") }
        if check.passed > 0 || (check.failed == 0 && check.running == 0) {
            parts.append("\(check.passed)/\(check.total) passed")
        }
        if check.skipped > 0 && check.failed == 0 && check.running == 0 && check.passed < check.total {
            parts.append("\(check.skipped) skipped")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Secondary row line: context (PR title or branch) plus active counts or rate-limit note.
    public static func rowSubtitle(for check: TranscriptCiCheck) -> String? {
        var parts: [String] = []
        switch check.kind {
        case .pullRequest:
            if let context = nonEmpty(check.title) ?? nonEmpty(check.branch) {
                parts.append(context)
            }
        case .workflowRun:
            if let branch = nonEmpty(check.branch) {
                parts.append(branch)
            } else if let runID = check.runID, nonEmpty(check.title) != nil {
                parts.append("run #\(runID)")
            }
        case .unknown:
            if let branch = nonEmpty(check.branch) {
                parts.append(branch)
            }
        }
        if check.isActive, let counts = countsSummary(for: check) {
            parts.append(counts)
        }
        if check.rateLimited {
            parts.append("rate limited")
        }
        if parts.isEmpty, let sha = check.shortSHA {
            parts.append(sha)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Trailing text for a finished target (`"passed · 6/6"`, `"failed · 2/6"`, `"cancelled"`).
    public static func finishedOutcome(for check: TranscriptCiCheck) -> String {
        guard check.total > 0 else { return check.status.label }
        switch check.status {
        case .passed:
            return "passed · \(check.passed)/\(check.total)"
        case .failed:
            return check.failed > 0 ? "failed · \(check.failed)/\(check.total)" : "failed"
        case .cancelled, .unknown, .queued, .running:
            return check.status.label
        }
    }

    /// Trailing ticking text for an active (queued/running) target.
    public static func activeElapsedText(for check: TranscriptCiCheck, nowMs: UInt64) -> String {
        if let anchor = check.elapsedAnchorMs, nowMs > anchor {
            return TranscriptCiDuration.format(ms: nowMs - anchor)
        }
        return check.status.label
    }

    public static func rowSpokenLabel(for check: TranscriptCiCheck) -> String {
        var parts = [rowTitle(for: check)]
        if let subtitle = rowSubtitle(for: check) {
            parts.append(subtitle.replacingOccurrences(of: " · ", with: ", "))
        }
        if check.isFinished {
            parts.append(finishedOutcome(for: check).replacingOccurrences(of: " · ", with: ", "))
        } else {
            parts.append(check.status.label)
        }
        return parts.joined(separator: ", ")
    }

    public static func sheetTitle(for check: TranscriptCiCheck) -> String {
        rowTitle(for: check)
    }

    /// Machine-voice metadata line inside the detail sheet (`owner/repo · branch · sha · open`).
    public static func sheetMetadataLine(for check: TranscriptCiCheck) -> String? {
        let parts = [
            nonEmpty(check.repo),
            nonEmpty(check.branch),
            check.shortSHA,
            nonEmpty(check.prState),
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Resolves the live check snapshot for an open sheet by canonical `id`. When the check is
    /// still in `checks`, returns the fresh copy (`isLive: true`); if it rolled off the server's
    /// capped list while the sheet was open, retains `lastKnown` (`isLive: false`) without
    /// dismissing the sheet.
    public static func resolveLiveCheck(id: String, in checks: [TranscriptCiCheck],
                                        lastKnown: TranscriptCiCheck) -> TranscriptCiLiveResolution {
        if let live = checks.first(where: { $0.id == id }) {
            return TranscriptCiLiveResolution(check: live, isLive: true)
        }
        return TranscriptCiLiveResolution(check: lastKnown, isLive: false)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func joinNonEmpty(_ values: [String?]) -> String {
        values.compactMap(nonEmpty).joined(separator: " · ")
    }
}
