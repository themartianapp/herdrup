import Foundation

/// The hibernation / wake lifecycle for one agent pane.
///
/// The server only reports a boolean `hibernated` plus `hibernated_since_unix_ms` on
/// `AgentInfo`, and delivers `pane.hibernated` / `pane.woke` / `pane.wake_failed` events.
/// Tracking the in-flight `.waking` and `.wakeFailed` phases here lets both the owner's
/// status-stream-backed views and a guest's polled views share one tested state machine.
public enum AgentWakePhase: Equatable, Sendable {
    case awake
    case sleeping(sinceUnixMs: UInt64?)
    case waking(sinceUnixMs: UInt64?)
    case wakeFailed(sinceUnixMs: UInt64?, error: String, attempts: Int?)

    public var isAwake: Bool {
        if case .awake = self { return true }
        return false
    }

    public var isSleeping: Bool {
        if case .sleeping = self { return true }
        return false
    }

    public var isWaking: Bool {
        if case .waking = self { return true }
        return false
    }

    public var isSleepingOrFailed: Bool {
        switch self {
        case .sleeping, .wakeFailed: return true
        case .awake, .waking: return false
        }
    }

    /// When the pane was hibernated, preserved through `.waking` and `.wakeFailed`.
    public var sinceUnixMs: UInt64? {
        switch self {
        case .awake: return nil
        case .sleeping(let since), .waking(let since), .wakeFailed(let since, _, _): return since
        }
    }

    /// Reconciles this phase with a fresh `AgentInfo` from `agent.list` / `agent.get`.
    ///
    /// A poll that still sees `hibernated: true` while a wake is in flight (or has failed)
    /// keeps `.waking` / `.wakeFailed` instead of reverting to `.sleeping`; once the server
    /// reports `hibernated` false/absent, every non-awake phase clears to `.awake`.
    public func applying(info: AgentInfo?) -> AgentWakePhase {
        guard let info else { return self }
        guard info.isHibernated else { return .awake }
        let since = info.hibernatedSinceUnixMs ?? sinceUnixMs
        switch self {
        case .awake, .sleeping:
            return .sleeping(sinceUnixMs: since)
        case .waking:
            return .waking(sinceUnixMs: since)
        case .wakeFailed(_, let error, let attempts):
            return .wakeFailed(sinceUnixMs: since, error: error, attempts: attempts)
        }
    }

    /// User tapped Wake / Retry, or sent a message to a sleeping agent.
    public func beginningWake(sinceUnixMs fallbackSince: UInt64? = nil) -> AgentWakePhase {
        switch self {
        case .awake:
            return .awake
        case .sleeping(let since):
            return .waking(sinceUnixMs: since ?? fallbackSince)
        case .waking(let since):
            return .waking(sinceUnixMs: since ?? fallbackSince)
        case .wakeFailed(let since, _, _):
            return .waking(sinceUnixMs: since ?? fallbackSince)
        }
    }

    /// A `pane.wake` RPC or `pane.wake_failed` event reported failure.
    public func failingWake(error: String, attempts: Int? = nil,
                            sinceUnixMs fallbackSince: UInt64? = nil) -> AgentWakePhase {
        if case .awake = self, fallbackSince == nil { return .awake }
        return .wakeFailed(sinceUnixMs: sinceUnixMs ?? fallbackSince, error: error, attempts: attempts)
    }

    /// Applies a hibernation lifecycle stream event for this pane.
    public func applying(event line: AgentStatusStreamLine) -> AgentWakePhase {
        switch line {
        case .paneHibernated(let event):
            return .sleeping(sinceUnixMs: event.hibernatedSinceUnixMs ?? sinceUnixMs)
        case .paneWoke:
            return .awake
        case .paneWakeFailed(let event):
            return .wakeFailed(sinceUnixMs: sinceUnixMs, error: event.error, attempts: event.attempts)
        default:
            return self
        }
    }
}

/// Per-pane wake phases for a roster, shared between the agents list and open panes.
public struct AgentWakeTracker: Equatable, Sendable {
    public private(set) var phases: [String: AgentWakePhase] = [:]

    public init() {}

    /// Fallback wake phase derived from `info` when no phase is tracked for a pane yet.
    public static func fallbackPhase(for info: AgentInfo?) -> AgentWakePhase {
        guard let info, info.isHibernated else { return .awake }
        return .sleeping(sinceUnixMs: info.hibernatedSinceUnixMs)
    }

    /// The current wake phase for `paneID`, falling back to `info` if no entry is tracked yet.
    public func phase(for paneID: String, fallback info: AgentInfo? = nil) -> AgentWakePhase {
        if let tracked = phases[paneID] { return tracked }
        return Self.fallbackPhase(for: info)
    }

    /// Reconciles one agent's tracked phase without touching other panes.
    public mutating func sync(agent info: AgentInfo) {
        guard !info.paneID.isEmpty else { return }
        let current = phases[info.paneID] ?? .awake
        let updated = current.applying(info: info)
        if updated.isAwake {
            phases.removeValue(forKey: info.paneID)
        } else {
            phases[info.paneID] = updated
        }
    }

    /// Reconciles every listed agent with its tracked phase and prunes awake entries.
    public mutating func sync(agents: [AgentInfo]) {
        var next: [String: AgentWakePhase] = [:]
        for info in agents where !info.paneID.isEmpty {
            let current = phases[info.paneID] ?? .awake
            let updated = current.applying(info: info)
            if !updated.isAwake {
                next[info.paneID] = updated
            }
        }
        phases = next
    }

    /// Applies one status-stream line (`pane.hibernated`, `pane.woke`, `pane.wake_failed`).
    /// Returns true when any pane's phase changed.
    @discardableResult
    public mutating func apply(_ line: AgentStatusStreamLine) -> Bool {
        let paneID: String
        switch line {
        case .paneHibernated(let event): paneID = event.paneID
        case .paneWoke(let event): paneID = event.paneID
        case .paneWakeFailed(let event): paneID = event.paneID
        default: return false
        }
        guard !paneID.isEmpty else { return false }
        let previous = phases[paneID] ?? .awake
        let updated = previous.applying(event: line)
        guard updated != previous else { return false }
        if updated.isAwake {
            phases.removeValue(forKey: paneID)
        } else {
            phases[paneID] = updated
        }
        return true
    }

    /// Marks `paneID` as waking (from sleeping or wakeFailed).
    public mutating func beginWake(paneID: String, sinceUnixMs: UInt64? = nil) {
        let current = phases[paneID] ?? (sinceUnixMs != nil ? .sleeping(sinceUnixMs: sinceUnixMs) : .sleeping(sinceUnixMs: nil))
        let updated = current.beginningWake(sinceUnixMs: sinceUnixMs)
        if !updated.isAwake {
            phases[paneID] = updated
        }
    }

    /// Marks `paneID` as wake-failed after a `pane.wake` RPC error (ignored if already awake).
    public mutating func failWake(paneID: String, error: String, attempts: Int? = nil) {
        guard let current = phases[paneID], !current.isAwake else { return }
        phases[paneID] = current.failingWake(error: error, attempts: attempts)
    }

    /// Pane IDs whose tracked wake phase differs from `previous` (added, removed, or changed).
    /// Used by `PaneWakeStore` to notify only the affected pane's per-key observer rather than
    /// every kept-alive pane in the app.
    public func changedPaneIDs(from previous: AgentWakeTracker) -> Set<String> {
        var changed: Set<String> = []
        for (paneID, phase) in phases where previous.phases[paneID] != phase {
            changed.insert(paneID)
        }
        for paneID in previous.phases.keys where phases[paneID] == nil {
            changed.insert(paneID)
        }
        return changed
    }
}

/// Shared wording and timestamp formatting for sleeping (hibernated) agents.
public enum AgentHibernation {
    /// Locale-formatted timestamp for when an agent went to sleep:
    /// - Same day: short time (e.g. `"06:11"` or `"6:11 AM"`).
    /// - Yesterday: `"yesterday <time>"`.
    /// - Earlier: short month/day + time (e.g. `"Dec 17, 06:11"`).
    public static func sinceTimeLabel(
        sinceUnixMs: UInt64?,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String? {
        guard let sinceUnixMs else { return nil }
        let date = Date(timeIntervalSince1970: Double(sinceUnixMs) / 1000)
        var cal = calendar
        cal.timeZone = timeZone
        cal.locale = locale

        let timeFormatter = DateFormatter()
        timeFormatter.locale = locale
        timeFormatter.timeZone = timeZone
        timeFormatter.dateStyle = .none
        timeFormatter.timeStyle = .short
        let time = timeFormatter.string(from: date)

        if cal.isDate(date, inSameDayAs: now) {
            return time
        }
        if let yesterday = cal.date(byAdding: .day, value: -1, to: now),
           cal.isDate(date, inSameDayAs: yesterday) {
            return "yesterday \(time)"
        }
        let dayFormatter = DateFormatter()
        dayFormatter.locale = locale
        dayFormatter.timeZone = timeZone
        dayFormatter.setLocalizedDateFormatFromTemplate("MMMd")
        return "\(dayFormatter.string(from: date)), \(time)"
    }

    /// Status line for the pane header and guest list row: `"Sleeping · since 06:11"` or `"Sleeping"`.
    public static func headerLabel(
        sinceUnixMs: UInt64?,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        guard let time = sinceTimeLabel(sinceUnixMs: sinceUnixMs, now: now,
                                        calendar: calendar, locale: locale, timeZone: timeZone) else {
            return "Sleeping"
        }
        return "Sleeping · since \(time)"
    }

    /// Uppercase guest status pill label: `"SLEEPING · SINCE 06:11"` or `"SLEEPING"`.
    public static func guestPillLabel(
        sinceUnixMs: UInt64?,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        headerLabel(sinceUnixMs: sinceUnixMs, now: now,
                    calendar: calendar, locale: locale, timeZone: timeZone).uppercased()
    }

    /// Inline ChatView note: `"Sleeping since 06:11. Sending a message wakes it."`
    public static func chatNote(
        sinceUnixMs: UInt64?,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        guard let time = sinceTimeLabel(sinceUnixMs: sinceUnixMs, now: now,
                                        calendar: calendar, locale: locale, timeZone: timeZone) else {
            return "Sleeping. Sending a message wakes it."
        }
        return "Sleeping since \(time). Sending a message wakes it."
    }

    /// Human-readable error line for a failed wake.
    public static func wakeFailedMessage(error: String) -> String {
        let trimmed = error.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Couldn't wake agent." }
        return "Couldn't wake agent: \(trimmed)"
    }
}
