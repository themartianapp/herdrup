import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Anonymous first-steps funnel count for brand-new installs (`POST {guest relay}/v1/first-step`).
///
/// Shares the guest relay origin, random install ID, ephemeral cookie-free session, and
/// Settings › About › "Share anonymous usage" switch with `UsagePing`:
/// - Only brand-new installs count (decided once on the very first launch when no prior
///   install data exists; an update never becomes new; if undecided, sends nothing).
/// - Stops for good 14 days after that first start (a clock set back never reopens it).
/// - Each step is sent at most once per install and marked sent only after HTTP 204.
/// - Failed sends are retried on later foregrounds, not on repeated observations, up to
///   `maxAttempts` times (never in a loop), so offline steps catch up within the 14 days.
/// - `connect_failed` is recorded only for the first failed attempt and only when no
///   computer has connected yet.
/// - Off means nothing is stored for sending and nothing is sent; switching back on sends
///   only steps that happen afterward.
/// - Never records steps from the offline demo.
public actor FirstSteps {
    public static let endpoint = UsagePing.relay.appendingPathComponent("v1/first-step")
    public static let windowDuration: TimeInterval = 14 * 86_400
    public static let maxAttempts = 5

    public enum Key {
        /// `"new"` or `"existing"`, decided once on the first launch and never changed.
        public static let cohort = "firstSteps.cohort"
        /// Unix timestamp (seconds) of the first launch for a `"new"` install.
        public static let startedAt = "firstSteps.startedAt"
        /// Highest Unix timestamp observed since `startedAt` so setting the clock back
        /// cannot extend or reopen the 14-day window.
        public static let highWaterClock = "firstSteps.highWaterClock"
        /// Latched `true` once 14 days have elapsed so a clock set back never reopens sending.
        public static let expired = "firstSteps.expired"
        /// Wire names of steps accepted by the relay with HTTP 204.
        public static let sent = "firstSteps.sent"
        /// Wire names of steps that exhausted `maxAttempts` without a 204.
        public static let exhausted = "firstSteps.exhausted"
        /// JSON-encoded `[String: PendingEntry]` of steps waiting to be sent.
        public static let pending = "firstSteps.pending"
    }

    /// Which herdr daemon answered on `connected`.
    public enum HerdrKind: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
        case ordinary
        case ours
    }

    /// Why the first connection attempt failed on `connect_failed`.
    public enum FailureReason: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
        case noAnswer = "no_answer"
        case loginRefused = "login_refused"
        case hostKey = "host_key"
        case herdrMissing = "herdr_missing"
        case herdrTooOld = "herdr_too_old"
        case other

        /// Maps existing HerdrKit / Foundation connection and pairing errors onto the
        /// fixed contract vocabulary.
        public init(error: Error) {
            if let transportError = error as? TransportError {
                switch transportError {
                case .connectTimedOut, .requestTimedOut, .connectFailed,
                     .closedBeforeResponse, .daemonUnavailable:
                    self = .noAnswer
                case .authenticationFailed, .passwordAuthUnsupported:
                    self = .loginRefused
                case .hostKeyRejected:
                    self = .hostKey
                case .herdrNotInstalled:
                    self = .herdrMissing
                case .herdrIncompatible:
                    self = .herdrTooOld
                case .socketCreationFailed, .pathTooLong, .writeFailed,
                     .requestTooLarge, .bridgeFailed, .machineCommandFailed,
                     .remoteShellFailed:
                    self = .other
                }
                return
            }
            if let pairingFailure = error as? PairingCoordinator.Failure {
                switch pairingFailure {
                case .noHostKeyToPin, .couldNotPinHostKey:
                    self = .hostKey
                case .pairing(let pairingError):
                    self.init(pairingError: pairingError)
                case .pairedButCouldNotSave:
                    self = .other
                }
                return
            }
            if let pairingError = error as? Pairing.Error {
                self.init(pairingError: pairingError)
                return
            }
            if let urlError = error as? URLError {
                switch urlError.code {
                case .timedOut, .cannotFindHost, .cannotConnectToHost,
                     .networkConnectionLost, .dnsLookupFailed, .notConnectedToInternet:
                    self = .noAnswer
                default:
                    self = .other
                }
                return
            }
            self = .other
        }

        private init(pairingError: Pairing.Error) {
            switch pairingError {
            case .unreachable:
                self = .noAnswer
            case .refused:
                self = .loginRefused
            case .unverifiedReply:
                self = .hostKey
            case .unsupportedVersion:
                self = .herdrTooOld
            case .notAPairingCode, .badResponse:
                self = .other
            }
        }
    }

    /// One of the seven contract steps. Carrying `HerdrKind` on `.connected` and
    /// `FailureReason` on `.connectFailed` makes it impossible to emit `herdr` or `reason`
    /// on any other step.
    public enum Step: Equatable, Hashable, Sendable {
        case opened
        case connectTried
        case connectFailed(FailureReason)
        case connected(HerdrKind)
        case agentSeen
        case messageSent
        case pushAllowed

        public var wireName: String {
            switch self {
            case .opened: return "opened"
            case .connectTried: return "connect_tried"
            case .connectFailed: return "connect_failed"
            case .connected: return "connected"
            case .agentSeen: return "agent_seen"
            case .messageSent: return "message_sent"
            case .pushAllowed: return "push_allowed"
            }
        }
    }

    private struct PendingEntry: Codable, Equatable {
        let step: String
        let herdr: HerdrKind?
        let reason: FailureReason?
        var attempts: Int

        init(step: Step, attempts: Int = 0) {
            self.step = step.wireName
            switch step {
            case .connected(let kind):
                self.herdr = kind
                self.reason = nil
            case .connectFailed(let reason):
                self.herdr = nil
                self.reason = reason
            default:
                self.herdr = nil
                self.reason = nil
            }
            self.attempts = attempts
        }

        var asStep: Step? {
            switch step {
            case "opened": return .opened
            case "connect_tried": return .connectTried
            case "connect_failed": return reason.map(Step.connectFailed)
            case "connected": return herdr.map(Step.connected)
            case "agent_seen": return .agentSeen
            case "message_sent": return .messageSent
            case "push_allowed": return .pushAllowed
            default: return nil
            }
        }
    }

    private static let cohortNew = "new"
    private static let cohortExisting = "existing"
    private static let cohortLock = NSLock()

    /// Standard `UserDefaults` keys written by earlier versions of HerdrUp. Presence of any
    /// of these on the first check means the install is an update, not a new install.
    public static let knownPriorStandardKeys: [String] = [
        UsagePing.Key.install,
        UsagePing.Key.lastSentDay,
        UsagePing.Key.enabled,
        "dev.herdr.savedHosts.v1",
        "dev.herdr.sharedMachines.v1",
        "sessions.selected",
        "notify.needsInput",
        "notify.dies",
        "notify.finishes",
        "notify.finishesMineOnly",
        "notify.gram",
        "ui.fontScale",
        "terminal.fontSize",
        "hasSeenGesturesHelp",
        "tui.classicPrompted",
        "herdrkit.remoteBridgeHosts.v1",
        "account.onboarding.done",
        "account.profile",
    ]

    /// Decides once whether this install is brand-new. Must be called at app launch BEFORE
    /// `UsagePing` creates an install ID. Never changes an already-recorded decision.
    /// Returns whether this install is eligible as a new install.
    @discardableResult
    public static func decideEligibility(
        hasPriorData: Bool,
        in defaults: UserDefaults,
        now: Date = Date()
    ) -> Bool {
        cohortLock.withLock {
            if let existing = defaults.string(forKey: Key.cohort) {
                return existing == cohortNew
            }
            let hasKnownPriorKey = knownPriorStandardKeys.contains {
                defaults.object(forKey: $0) != nil
            }
            if hasPriorData || hasKnownPriorKey {
                defaults.set(cohortExisting, forKey: Key.cohort)
                return false
            }
            let ts = now.timeIntervalSince1970
            guard ts.isFinite, ts > 0 else {
                defaults.set(cohortExisting, forKey: Key.cohort)
                return false
            }
            defaults.set(cohortNew, forKey: Key.cohort)
            defaults.set(ts, forKey: Key.startedAt)
            defaults.set(ts, forKey: Key.highWaterClock)
            return true
        }
    }

    /// Removes any queued unsent steps (e.g. when the user turns off the usage switch).
    public static func clearPending(in defaults: UserDefaults) {
        defaults.removeObject(forKey: Key.pending)
    }

    /// Builds the exact contract JSON body, or `nil` when `install`, `version`, or `build`
    /// would be rejected by the relay.
    public static func body(
        install: String,
        platform: UsagePing.Platform,
        version: String,
        build: String,
        step: Step
    ) -> Data? {
        guard UsagePing.isInstallID(install),
              UsagePing.isVersionField(version),
              UsagePing.isVersionField(build)
        else { return nil }

        var json = #"{"v":1,"install":"\#(install)","app":"\#(platform.rawValue)","#
            + #""version":"\#(version)","build":"\#(build)","step":"\#(step.wireName)""#
        switch step {
        case .connected(let kind):
            json += #","herdr":"\#(kind.rawValue)""#
        case .connectFailed(let reason):
            json += #","reason":"\#(reason.rawValue)""#
        case .opened, .connectTried, .agentSeen, .messageSent, .pushAllowed:
            break
        }
        json += "}"
        return Data(json.utf8)
    }

    // MARK: Sending

    private let endpoint: URL
    private let defaults: UserDefaults
    private let now: @Sendable () -> Date
    private let send: UsagePing.Send
    private var inFlight: Set<String> = []
    private var flushing = false

    public init(
        endpoint: URL = FirstSteps.endpoint,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = { Date() },
        send: UsagePing.Send? = nil
    ) {
        self.endpoint = endpoint
        self.defaults = defaults
        self.now = now
        self.send = send ?? UsagePing.urlSessionSend()
    }

    /// Called on app start / foreground: queues `.opened` (if not already sent/exhausted)
    /// and attempts one send pass over all pending steps (including any that happened offline).
    /// Returns how many steps the relay accepted with HTTP 204.
    @discardableResult
    public func foregrounded(
        platform: UsagePing.Platform,
        version: String,
        build: String
    ) async -> Int {
        guard isActiveWindow(), UsagePing.isEnabled(in: defaults) else { return 0 }
        _ = enqueueIfEligible(.opened)
        return await flushPending(platform: platform, version: version, build: build)
    }

    /// Records a step and makes one send attempt for it. Returns `true` when the relay
    /// accepted the step with HTTP 204.
    @discardableResult
    public func record(
        _ step: Step,
        isDemo: Bool = false,
        platform: UsagePing.Platform,
        version: String,
        build: String
    ) async -> Bool {
        guard !isDemo else { return false }
        guard isActiveWindow(), UsagePing.isEnabled(in: defaults) else { return false }
        guard enqueueIfEligible(step) else { return false }
        return await sendOne(stepName: step.wireName, platform: platform, version: version, build: build)
    }

    /// Attempts once to send each currently pending step, and if new steps become pending
    /// while a pass is running, starts another pass for those untried steps. A step that
    /// failed in this run is never tried again in the same run (no retry loop). Turning
    /// the switch off stops immediately. Returns how many steps the relay accepted with 204.
    @discardableResult
    public func flushPending(
        platform: UsagePing.Platform,
        version: String,
        build: String
    ) async -> Int {
        guard !flushing else { return 0 }
        guard isActiveWindow(), UsagePing.isEnabled(in: defaults) else { return 0 }
        flushing = true
        defer { flushing = false }

        var tried: Set<String> = []
        var accepted = 0
        while isActiveWindow(), UsagePing.isEnabled(in: defaults) {
            let names = loadPending().keys
                .filter { !tried.contains($0) && !inFlight.contains($0) }
                .sorted()
            guard !names.isEmpty else { break }
            for name in names {
                guard isActiveWindow(), UsagePing.isEnabled(in: defaults) else { return accepted }
                tried.insert(name)
                if await sendOne(stepName: name, platform: platform, version: version, build: build) {
                    accepted += 1
                }
            }
        }
        return accepted
    }

    // MARK: Eligibility & Window

    private func isActiveWindow() -> Bool {
        guard defaults.string(forKey: Key.cohort) == Self.cohortNew else { return false }
        if defaults.bool(forKey: Key.expired) { return false }
        guard let startedAt = defaults.object(forKey: Key.startedAt) as? Double,
              startedAt.isFinite, startedAt > 0
        else { return false }

        let current = now().timeIntervalSince1970
        let storedHighWater = defaults.object(forKey: Key.highWaterClock) as? Double
        let previousHighWater = (storedHighWater?.isFinite == true) ? max(startedAt, storedHighWater!) : startedAt
        let effective = max(current, previousHighWater)
        if current.isFinite, current > previousHighWater {
            defaults.set(current, forKey: Key.highWaterClock)
        }
        if effective >= startedAt + Self.windowDuration {
            defaults.set(true, forKey: Key.expired)
            defaults.removeObject(forKey: Key.pending)
            return false
        }
        return true
    }

    // MARK: Persistence

    private func sentSet() -> Set<String> {
        Set(defaults.stringArray(forKey: Key.sent) ?? [])
    }

    private func markSent(_ name: String) {
        var sent = sentSet()
        sent.insert(name)
        defaults.set(Array(sent).sorted(), forKey: Key.sent)
    }

    private func exhaustedSet() -> Set<String> {
        Set(defaults.stringArray(forKey: Key.exhausted) ?? [])
    }

    private func markExhausted(_ name: String) {
        var exhausted = exhaustedSet()
        exhausted.insert(name)
        defaults.set(Array(exhausted).sorted(), forKey: Key.exhausted)
    }

    private func loadPending() -> [String: PendingEntry] {
        guard let data = defaults.data(forKey: Key.pending),
              let decoded = try? JSONDecoder().decode([String: PendingEntry].self, from: data)
        else { return [:] }
        return decoded
    }

    private func savePending(_ map: [String: PendingEntry]) {
        if map.isEmpty {
            defaults.removeObject(forKey: Key.pending)
        } else if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: Key.pending)
        }
    }

    private func enqueueIfEligible(_ step: Step) -> Bool {
        UsagePing.switchLock.lock()
        defer { UsagePing.switchLock.unlock() }
        guard UsagePing.isEnabled(in: defaults) else { return false }
        let name = step.wireName
        let sent = sentSet()
        let exhausted = exhaustedSet()
        var pending = loadPending()

        if sent.contains(name) || exhausted.contains(name) || pending[name] != nil {
            return false
        }
        // `connect_failed` is only recorded for the first failed attempt and only when no
        // computer has connected yet.
        if case .connectFailed = step {
            let connectedName = Step.connected(.ours).wireName
            if sent.contains(connectedName)
                || exhausted.contains(connectedName)
                || pending[connectedName] != nil
            {
                return false
            }
        }
        pending[name] = PendingEntry(step: step)
        savePending(pending)
        return true
    }

    private func sendOne(
        stepName: String,
        platform: UsagePing.Platform,
        version: String,
        build: String
    ) async -> Bool {
        guard !inFlight.contains(stepName),
              let install = UsagePing.enabledInstallID(in: defaults),
              let entry = loadPending()[stepName], let step = entry.asStep,
              let body = Self.body(
                install: install,
                platform: platform,
                version: version,
                build: build,
                step: step
              )
        else { return false }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = UsagePing.timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        guard UsagePing.enabledInstallID(in: defaults) == install else { return false }
        inFlight.insert(stepName)
        let status = await send(request)
        inFlight.remove(stepName)
        return finishSend(stepName, install: install, status: status)
    }

    private func finishSend(_ stepName: String, install: String, status: Int?) -> Bool {
        // Off deletes the ID and queue together. An old reply must never restore a
        // deleted entry or consume a new one recorded after sharing was re-enabled.
        UsagePing.switchLock.lock()
        defer { UsagePing.switchLock.unlock() }
        guard UsagePing.isEnabled(in: defaults),
              defaults.string(forKey: UsagePing.Key.install) == install else { return false }
        var pending = loadPending()
        guard var entry = pending[stepName] else { return false }
        if status == 204 {
            pending.removeValue(forKey: stepName)
            savePending(pending)
            markSent(stepName)
            return true
        }

        entry.attempts += 1
        if entry.attempts >= Self.maxAttempts {
            pending.removeValue(forKey: stepName)
            savePending(pending)
            markExhausted(stepName)
        } else {
            pending[stepName] = entry
            savePending(pending)
        }
        return false
    }
}
