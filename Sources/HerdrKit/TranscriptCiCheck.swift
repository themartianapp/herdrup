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

    /// Queued or running status indicates work is still in flight.
    public var isActive: Bool {
        switch self {
        case .queued, .running: return true
        case .passed, .failed, .cancelled, .unknown: return false
        }
    }

    /// Confirmed terminal outcomes only (`passed`, `failed`, `cancelled`).
    /// Queued, running, and unconfirmed (`unknown`) statuses are never finished.
    public var isFinished: Bool {
        switch self {
        case .passed, .failed, .cancelled: return true
        case .queued, .running, .unknown: return false
        }
    }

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
            status: try c.decodeIfPresent(TranscriptCiCheckStatus.self, forKey: .status) ?? .unknown,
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

    /// True when the server has not confirmed this snapshot (before the first GitHub poll, or when
    /// an unfinished snapshot became stale / rate-limited while retaining last-known counters/jobs).
    public var isUnconfirmed: Bool {
        status == .unknown
    }

    /// True when this target is awaiting its first GitHub fetch (`status == .unknown`,
    /// `fetchedMs == nil`, and not paused by rate limits). Distinct from a fetched/stale or
    /// rate-limited unknown snapshot, which displays `"Status unknown"`.
    public var isChecking: Bool {
        status == .unknown && fetchedMs == nil && !rateLimited
    }

    /// Pure display state (kind, dot tone, row label, sheet headline) for this check.
    public var displayState: TranscriptCiCheckDisplayState {
        TranscriptCiCheckDisplayState(for: self)
    }

    /// True while any job is confirmed executing or queued, independent of whether another job has
    /// already failed (`herdr` sets rollup to `.failed` on the first failure even while `running > 0`).
    /// Always `false` when `status == .unknown` so retained last-known counters never drive live
    /// ticking timers or claim jobs are actively running right now.
    public var isInProgress: Bool {
        !isUnconfirmed && (status.isActive || running > 0)
    }

    /// True only for confirmed terminal outcomes (`passed`, `failed`, `cancelled`) with zero
    /// outstanding jobs. Unconfirmed (`unknown`) snapshots and targets with `running > 0` are
    /// never finished.
    public var isFinished: Bool {
        status.isFinished && running == 0
    }

    /// True while this target remains visible in the open section and keeps active polling
    /// (either jobs are still in flight or its status has not yet been confirmed by GitHub).
    public var isActive: Bool {
        !isFinished
    }

    /// True when the confirmed rollup or any reported job has failed (even while other jobs are
    /// still executing or queued). False when `status == .unknown` because retained counts are
    /// last-known rather than confirmed current state.
    public var hasFailure: Bool {
        !isUnconfirmed && (status == .failed || failed > 0)
    }

    /// Semantic dot tone preserving the failure indicator while other jobs are still in flight,
    /// and staying neutral (`.idle`) while status is unconfirmed (`unknown`).
    public var tone: TranscriptCiTone {
        if isUnconfirmed { return .idle }
        if hasFailure { return .died }
        if status == .queued { return .idle }
        if isInProgress { return .working }
        return status.tone
    }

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
            kind: try c.decodeIfPresent(TranscriptCiCheckKind.self, forKey: .kind) ?? .unknown,
            repo: try c.decode(String.self, forKey: .repo),
            pullRequest: try c.decodeIfPresent(UInt64.self, forKey: .pullRequest),
            runID: try c.decodeIfPresent(UInt64.self, forKey: .runID),
            title: try c.decodeIfPresent(String.self, forKey: .title),
            branch: try c.decodeIfPresent(String.self, forKey: .branch),
            headSHA: try c.decodeIfPresent(String.self, forKey: .headSHA),
            prState: try c.decodeIfPresent(String.self, forKey: .prState),
            url: try c.decodeIfPresent(String.self, forKey: .url),
            status: try c.decodeIfPresent(TranscriptCiCheckStatus.self, forKey: .status) ?? .unknown,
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

// MARK: - Display state & cold-open poll schedule

/// Pure display state for a CI check's status dot, card row trailing label, and detail-sheet
/// headline. Distinguishes a cold-cache initial fetch (`status == .unknown`, `fetchedMs == nil`,
/// not rate-limited -> `"Checking…"` with a neutral `.idle` dot) from a fetched or rate-limited
/// unknown status (`"Status unknown"`).
public struct TranscriptCiCheckDisplayState: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case checking
        case unknown
        case queued
        case running
        case failing
        case passed
        case failed
        case cancelled
    }

    public let kind: Kind
    public let tone: TranscriptCiTone
    /// Compact trailing label for card rows (`"Checking…"`, `"status unknown"`, `"passed · 6/6"`, etc.).
    public let rowLabel: String
    /// Headline status prefix for the detail sheet (`"Checking…"`, `"Status unknown"`, `"Running"`, etc.).
    public let sheetHeadline: String

    public init(for check: TranscriptCiCheck) {
        if check.isChecking {
            self.kind = .checking
            self.tone = .idle
            self.rowLabel = "Checking…"
            self.sheetHeadline = "Checking…"
            return
        }
        if check.isUnconfirmed {
            self.kind = .unknown
            self.tone = .idle
            self.rowLabel = "status unknown"
            self.sheetHeadline = "Status unknown"
            return
        }
        if check.isInProgress && check.hasFailure {
            self.kind = .failing
            self.tone = .died
            self.rowLabel = "failing"
            self.sheetHeadline = "Failing"
            return
        }
        switch check.status {
        case .queued:
            self.kind = .queued
            self.tone = .idle
            self.rowLabel = "queued"
            self.sheetHeadline = "Queued"
        case .running:
            self.kind = .running
            self.tone = .working
            self.rowLabel = "running"
            self.sheetHeadline = "Running"
        case .passed:
            self.kind = .passed
            self.tone = .done
            self.rowLabel = check.total > 0 ? "passed · \(check.passed)/\(check.total)" : "passed"
            self.sheetHeadline = "Passed"
        case .failed:
            self.kind = .failed
            self.tone = .died
            if check.total > 0, check.failed > 0 {
                self.rowLabel = "failed · \(check.failed)/\(check.total)"
            } else {
                self.rowLabel = "failed"
            }
            self.sheetHeadline = "Failed"
        case .cancelled:
            self.kind = .cancelled
            self.tone = .idle
            self.rowLabel = "cancelled"
            self.sheetHeadline = "Cancelled"
        case .unknown:
            self.kind = .unknown
            self.tone = .idle
            self.rowLabel = "status unknown"
            self.sheetHeadline = "Status unknown"
        }
    }
}

/// Pure cadence controller for cold-cache CI check polling.
///
/// When `herdr` first surfaces a PR/workflow check before GitHub has replied (`isChecking`:
/// `status == .unknown`, `fetchedMs == nil`, not rate-limited), waiting the full 10 s active CI
/// poll interval leaves `"Checking…"` on screen much longer than GitHub takes to respond.
/// This schedule runs a short burst of 2.5 s follow-up ticks (`maxFastTicks = 3`) and then falls
/// back to the normal 10 s active CI cadence (or immediately once every check has `fetchedMs != nil`).
public struct TranscriptCiColdPollSchedule: Equatable, Sendable {
    public static let fastIntervalMs: UInt64 = 2_500
    public static let normalActiveIntervalMs: UInt64 = 10_000
    public static let maxFastTicks: Int = 3

    private var coldCheckIDs: Set<String> = []
    public private(set) var completedFastTicks: Int = 0

    public init() {}

    /// Updates tracked cold check IDs from the latest snapshot. Returns `true` when at least one
    /// newly cold check appeared so a sleeping poll loop can wake and reschedule at the fast cadence.
    @discardableResult
    public mutating func observe(checks: [TranscriptCiCheck]) -> Bool {
        let currentCold = Set(checks.filter(\.isChecking).map(\.id))
        if currentCold.isEmpty {
            coldCheckIDs.removeAll()
            completedFastTicks = 0
            return false
        }
        let hasNewCold = !currentCold.isSubset(of: coldCheckIDs)
        coldCheckIDs = currentCold
        if hasNewCold {
            completedFastTicks = 0
        }
        return hasNewCold
    }

    /// True when the next poll should use the fast cold-open interval (`fastIntervalMs`).
    public func wantsFastPoll(for checks: [TranscriptCiCheck]) -> Bool {
        checks.contains(where: \.isChecking) && completedFastTicks < Self.maxFastTicks
    }

    /// Recommended CI poll delay in milliseconds for `checks`, or `nil` when no checks are active.
    public func pollIntervalMs(for checks: [TranscriptCiCheck]) -> UInt64? {
        if wantsFastPoll(for: checks) {
            return Self.fastIntervalMs
        }
        if checks.contains(where: \.isActive) {
            return Self.normalActiveIntervalMs
        }
        return nil
    }

    /// Records that a fast cold-open wait completed (not cancelled) and triggered a refresh.
    public mutating func recordCompletedFastTick() {
        completedFastTicks = min(completedFastTicks + 1, Self.maxFastTicks)
    }
}

// MARK: - Presentation & formatting

/// Counts for the CI Checks card header and finished-targets disclosure row.
public struct TranscriptCiCheckCounts: Equatable, Sendable {
    /// Targets currently running without any failures yet.
    public let running: Int
    /// Targets queued without any failures yet.
    public let queued: Int
    /// Targets still in progress (`isInProgress`) that already have a failure (`status == .failed`
    /// or `failed > 0`).
    public let failing: Int
    /// Targets awaiting their first GitHub fetch (`status == .unknown`, `fetchedMs == nil`, not rate-limited).
    public let checking: Int
    /// Targets whose status is unconfirmed after a fetch or while rate-limited (`status == .unknown`, `!isChecking`).
    public let unknown: Int
    /// Confirmed finished targets with `.passed` status and zero outstanding jobs.
    public let passed: Int
    /// Confirmed finished targets with `.failed` status and zero outstanding jobs.
    public let failed: Int
    /// Confirmed finished targets with `.cancelled` status and zero outstanding jobs.
    public let cancelled: Int

    /// Targets with jobs still executing or queued.
    public var inProgress: Int { running + queued + failing }
    /// Targets shown in the open/active section (in-progress plus checking and unconfirmed).
    public var active: Int { inProgress + checking + unknown }
    /// Confirmed terminal targets folded into the finished disclosure row.
    public var finished: Int { passed + failed + cancelled }

    public init(_ checks: [TranscriptCiCheck]) {
        var running = 0
        var queued = 0
        var failing = 0
        var checking = 0
        var unknown = 0
        var passed = 0
        var failed = 0
        var cancelled = 0
        for check in checks {
            if check.isFinished {
                switch check.status {
                case .passed: passed += 1
                case .failed: failed += 1
                case .cancelled: cancelled += 1
                case .queued, .running, .unknown: break
                }
            } else if check.isInProgress {
                if check.hasFailure {
                    failing += 1
                } else if check.status == .queued {
                    queued += 1
                } else {
                    running += 1
                }
            } else if check.isChecking {
                checking += 1
            } else {
                unknown += 1
            }
        }
        self.running = running
        self.queued = queued
        self.failing = failing
        self.checking = checking
        self.unknown = unknown
        self.passed = passed
        self.failed = failed
        self.cancelled = cancelled
    }

    /// Summary shown after `CI CHECKS · ` in the card header.
    public var headerSummary: String {
        if active > 0 {
            let parts = [
                failing > 0 ? "\(failing) failing" : nil,
                running > 0 ? "\(running) running" : nil,
                queued > 0 ? "\(queued) queued" : nil,
                checking > 0 ? "\(checking) checking" : nil,
                unknown > 0 ? "\(unknown) unknown" : nil,
            ].compactMap { $0 }
            return parts.joined(separator: " · ")
        }
        let parts = [
            failed > 0 ? "\(failed) failed" : nil,
            passed > 0 ? "\(passed) passed" : nil,
            cancelled > 0 ? "\(cancelled) cancelled" : nil,
        ].compactMap { $0 }
        return parts.isEmpty ? "0 checks" : parts.joined(separator: " · ")
    }

    /// Disclosure row label for confirmed finished targets folded below active ones.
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
    /// True when the parent check's resolved snapshot is stale or unconfirmed (either the check
    /// left the daemon's recent list or its rollup status is `.unknown`), so retained job entries
    /// reflect last-known state rather than live progress and must not tick elapsed timers.
    public let isStale: Bool

    /// True only when this row represents a fresh, actively queued/running job with a non-zero
    /// start timestamp. Always `false` when `isStale` is true so live timers stop while freshness
    /// is unconfirmed.
    public var ticksLiveElapsed: Bool {
        !isStale && job.status.isActive && (job.startedMs ?? 0) > 0
    }

    private struct URLNameKey: Hashable {
        let url: String
        let name: String
    }

    /// Builds rows for a resolved check snapshot, propagating whether the snapshot is stale /
    /// unconfirmed (`resolved.isUnconfirmed`, covering both `!resolved.isLive` and
    /// `resolved.check.isUnconfirmed`).
    public static func rows(for resolved: TranscriptCiLiveResolution) -> [TranscriptCiJobRow] {
        rows(for: resolved.check.jobs, isStale: resolved.isUnconfirmed)
    }

    /// Builds rows with length-prefixed, collision-free IDs that include both trimmed URL and
    /// job name before any duplicate occurrence index:
    /// - Non-empty `url` -> `"url:\(url.utf8.count):\(url):\(name.utf8.count):\(name):\(occurrence)"`
    /// - Missing/empty `url` -> `"name:\(name.utf8.count):\(name):\(occurrence)"`
    /// Length-prefixing guarantees strict injectivity across arbitrary strings (including `:`,
    /// `#`, digits, or spoofed prefixes) and keeps IDs attached to distinct jobs even when they
    /// share a run URL and swap order across status updates.
    private static func rows(for jobs: [TranscriptCiJob], isStale: Bool) -> [TranscriptCiJobRow] {
        var seenURLName: [URLNameKey: Int] = [:]
        var seenName: [String: Int] = [:]
        return jobs.map { job in
            let rowID: String
            if let rawURL = job.url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty {
                let key = URLNameKey(url: rawURL, name: job.name)
                let index = seenURLName[key, default: 0]
                seenURLName[key] = index + 1
                rowID = "url:\(rawURL.utf8.count):\(rawURL):\(job.name.utf8.count):\(job.name):\(index)"
            } else {
                let index = seenName[job.name, default: 0]
                seenName[job.name] = index + 1
                rowID = "name:\(job.name.utf8.count):\(job.name):\(index)"
            }
            let trimmedDetail = job.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseStatusLabel = Self.humanStatusLabel(status: job.status, conclusion: job.conclusion)
            let statusLabel = (isStale && job.status.isActive)
                ? "last known: \(baseStatusLabel)"
                : baseStatusLabel
            let tone: TranscriptCiTone = (isStale && job.status.isActive) ? .idle : job.status.tone
            return TranscriptCiJobRow(
                id: rowID,
                job: job,
                tone: tone,
                statusLabel: statusLabel,
                detail: (trimmedDetail?.isEmpty == false) ? trimmedDetail : nil,
                isStale: isStale
            )
        }
    }

    /// Elapsed or completed duration for this check run. Never computes a live `nowMs - started`
    /// duration when `isStale` is true (parent snapshot is unconfirmed or no longer live).
    public func durationText(nowMs: UInt64? = nil) -> String? {
        guard let started = job.startedMs, started > 0 else { return nil }
        if let completed = job.completedMs, completed >= started {
            return TranscriptDuration.format(ms: completed - started)
        }
        if !isStale, job.status.isActive, let nowMs, nowMs > started {
            return TranscriptDuration.format(ms: nowMs - started)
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
    /// Fresh live match in the latest transcript snapshot, or `nil` when the target rolled off
    /// the server's capped list while the sheet was open.
    public let liveMatch: TranscriptCiCheck?
    /// The check snapshot to render (`liveMatch` when present, otherwise `lastKnown`).
    public let check: TranscriptCiCheck
    /// True when the check is still present in the latest transcript snapshot.
    public var isLive: Bool { liveMatch != nil }

    /// True when sheet freshness is unconfirmed — either because the check left the daemon's
    /// recent list (`!isLive`) or because the server's rollup status is `.unknown`.
    public var isUnconfirmed: Bool { !isLive || check.isUnconfirmed }

    /// Alias for `isUnconfirmed` reflecting that retained counters/jobs are last-known rather
    /// than confirmed live state.
    public var isStale: Bool { isUnconfirmed }

    /// True only when the check is live, confirmed, and still has jobs in flight. Always `false`
    /// when `!isLive` or `check.isUnconfirmed`, stopping the check-level live elapsed timer.
    public var ticksLiveElapsed: Bool { !isUnconfirmed && check.isInProgress }

    /// Semantic dot tone for the detail sheet summary. Stays neutral (`.idle`) whenever the
    /// snapshot is unconfirmed or no longer live.
    public var tone: TranscriptCiTone { isUnconfirmed ? .idle : check.tone }

    /// Headline status summary line inside the detail sheet, downgrading retained state to
    /// last-known wording whenever `!isLive` or `check.isUnconfirmed`.
    public var summaryText: String {
        TranscriptCiCheckPresentation.sheetStatusSummary(for: self)
    }

    /// Section heading for the detail sheet's jobs card (`LAST-KNOWN CHECKS · N` when stale or
    /// unconfirmed, otherwise `CHECKS · N`).
    public var jobsHeader: String {
        TranscriptCiCheckPresentation.sheetJobsHeader(for: self, rowCount: check.jobs.count)
    }

    /// Individual job rows built with this resolution's freshness (`isStale = isUnconfirmed`).
    public var jobRows: [TranscriptCiJobRow] {
        TranscriptCiJobRow.rows(for: self)
    }

    public init(liveMatch: TranscriptCiCheck?, lastKnown: TranscriptCiCheck) {
        self.liveMatch = liveMatch
        self.check = liveMatch ?? lastKnown
    }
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

    /// Compact check-count summary (e.g. `"2 queued"`, `"1 pending · 2/3 passed"`,
    /// `"1 failed · 2 pending · 1/4 passed"`).
    /// When the rollup is `.queued`, the wire `running` count represents queued jobs (`queued`);
    /// otherwise it combines executing and queued jobs (`pending`).
    public static func countsSummary(for check: TranscriptCiCheck) -> String? {
        guard check.total > 0 || check.failed > 0 || check.running > 0 else { return nil }
        var parts: [String] = []
        if check.failed > 0 { parts.append("\(check.failed) failed") }
        if check.running > 0 {
            let inFlightWord = check.status == .queued ? "queued" : "pending"
            parts.append("\(check.running) \(inFlightWord)")
        }
        if check.total > 0 && (check.passed > 0 || (check.failed == 0 && check.running == 0)) {
            parts.append("\(check.passed)/\(check.total) passed")
        }
        if check.skipped > 0 && check.failed == 0 && check.running == 0 && check.passed < check.total {
            parts.append("\(check.skipped) skipped")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Secondary row line: context (PR title or branch) plus active counts (marked `last known`
    /// when `status == .unknown`) or rate-limit note.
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
            parts.append(check.isUnconfirmed ? "last known: \(counts)" : counts)
        }
        if check.rateLimited {
            parts.append("rate limited")
        }
        if parts.isEmpty, let sha = check.shortSHA {
            parts.append(sha)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Trailing text for a finished or non-ticking target (`"passed · 6/6"`, `"failed · 2/6"`,
    /// `"cancelled"`, `"Checking…"` during initial cold fetch, `"status unknown"` once fetched).
    public static func finishedOutcome(for check: TranscriptCiCheck) -> String {
        TranscriptCiCheckDisplayState(for: check).rowLabel
    }

    /// Trailing ticking elapsed text for an in-progress target.
    public static func activeElapsedText(for check: TranscriptCiCheck, nowMs: UInt64) -> String {
        if let anchor = check.elapsedAnchorMs, nowMs > anchor {
            return TranscriptDuration.format(ms: nowMs - anchor)
        }
        return check.isChecking ? "Checking…" : check.status.label
    }

    /// Trailing text for an in-progress row in the CI Checks card, keeping the failure indicator
    /// visible when a check already has failures while other jobs are still pending.
    public static func rowActiveTrailingText(for check: TranscriptCiCheck, nowMs: UInt64) -> String {
        if check.hasFailure {
            if let anchor = check.elapsedAnchorMs, nowMs > anchor {
                return "failing · \(TranscriptDuration.format(ms: nowMs - anchor))"
            }
            if check.running > 0 {
                return "failing · \(check.running) pending"
            }
            return "failing"
        }
        return activeElapsedText(for: check, nowMs: nowMs)
    }

    /// Headline status summary line inside the detail sheet (e.g. `"Running · 1 pending · 2/3 passed"`,
    /// `"Queued · 2 queued"`, `"Failing · 1 failed · 2 pending · 1/4 passed"`,
    /// `"Checking…"` during cold-cache initial fetch,
    /// `"Status unknown · last known: 1 failed · 2 pending · 1/4 passed"`,
    /// `"Last known: running · 1 pending · 2/3 passed"` when displaced from recent checks).
    public static func sheetStatusSummary(for resolved: TranscriptCiLiveResolution) -> String {
        let check = resolved.check
        if check.isUnconfirmed {
            let headline = (resolved.isLive && check.isChecking) ? "Checking…" : "Status unknown"
            guard let counts = countsSummary(for: check) else { return headline }
            return "\(headline) · last known: \(counts)"
        }
        if !resolved.isLive {
            let base = (check.isInProgress && check.hasFailure) ? "failing" : check.status.label
            guard let counts = countsSummary(for: check) else { return "Last known: \(base)" }
            return "Last known: \(base) · \(counts)"
        }
        let base = check.displayState.sheetHeadline
        guard let counts = countsSummary(for: check) else { return base }
        return "\(base) · \(counts)"
    }

    /// Section heading for the detail sheet's jobs card (`LAST-KNOWN CHECKS · N` when stale/unconfirmed,
    /// or `CHECKS · 0` while live cold-cache initial fetch has no jobs yet).
    public static func sheetJobsHeader(for resolved: TranscriptCiLiveResolution, rowCount: Int) -> String {
        if resolved.isLive && resolved.check.isChecking && rowCount == 0 {
            return "CHECKS · 0"
        }
        return resolved.isUnconfirmed ? "LAST-KNOWN CHECKS · \(rowCount)" : "CHECKS · \(rowCount)"
    }

    public static func rowSpokenLabel(for check: TranscriptCiCheck) -> String {
        var parts = [rowTitle(for: check)]
        if let subtitle = rowSubtitle(for: check) {
            parts.append(subtitle.replacingOccurrences(of: " · ", with: ", "))
        }
        if check.isFinished {
            parts.append(finishedOutcome(for: check).replacingOccurrences(of: " · ", with: ", "))
        } else if check.isInProgress && check.hasFailure {
            parts.append("failing, in progress")
        } else if check.isChecking {
            parts.append("Checking…")
        } else {
            parts.append(check.status.label)
        }
        return parts.joined(separator: ", ")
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
    /// still in `checks`, returns the fresh copy (`isLive: true`, `liveMatch != nil`); if it
    /// rolled off the server's capped list while the sheet was open, retains `lastKnown`
    /// (`isLive: false`, `liveMatch == nil`) without dismissing the sheet.
    public static func resolveLiveCheck(id: String, in checks: [TranscriptCiCheck],
                                        lastKnown: TranscriptCiCheck) -> TranscriptCiLiveResolution {
        TranscriptCiLiveResolution(liveMatch: checks.first { $0.id == id }, lastKnown: lastKnown)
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
