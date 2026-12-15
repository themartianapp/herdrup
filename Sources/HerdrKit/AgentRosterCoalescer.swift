import Foundation

/// Holds back roster publications so a burst of live changes reaches the list as one.
///
/// Every published roster re-renders the whole agent list on the main thread. With about
/// a hundred agents, a stream of status, turn and background-work events (and the
/// `agent.list` reloads they trigger) published one by one kept the main thread busy past
/// the iOS watchdog (0x8BADF00D). The coalescer publishes the first change after a quiet
/// window at once, then keeps every later change inside the window in `pending`, replacing
/// it each time, and hands the newest one back from `flush` when the window ends. Nothing
/// is dropped: each offered roster already contains the changes before it, so the newest
/// one is the state the list would have reached by publishing all of them in order.
///
/// A caller that must see its result at once (pull to refresh, opening or closing a pane,
/// the first load) uses `publishImmediately`, which discards the pending roster it
/// supersedes and restarts the window.
public struct AgentRosterCoalescer: Equatable, Sendable {
    /// One roster as `receiveRoster` publishes it.
    public struct Update: Equatable, Sendable {
        public let agents: [AgentInfo]
        public let accounts: [CredentialAccount]

        public init(agents: [AgentInfo], accounts: [CredentialAccount]) {
            self.agents = agents
            self.accounts = accounts
        }
    }

    public enum Decision: Equatable, Sendable {
        /// Publish this roster now.
        case publish(Update)
        /// Held in `pending`; call `flush` after this delay.
        case scheduleFlush(after: Duration)
        /// Held in `pending`, replacing an older held roster whose flush is already scheduled.
        case coalesced
    }

    /// At most one publication per window while changes keep arriving.
    public static let defaultWindow: Duration = .milliseconds(250)

    public let window: Duration
    /// The newest roster not published yet. Reads of "the current roster" (patching the
    /// next live event onto it, for one) must prefer it over the published one.
    public private(set) var pending: Update?
    private var lastPublished: ContinuousClock.Instant?

    public init(window: Duration = Self.defaultWindow) {
        self.window = window
    }

    /// A new roster. Published at once when the window since the last publication has
    /// passed; otherwise held.
    public mutating func offer(_ update: Update, at now: ContinuousClock.Instant) -> Decision {
        if pending != nil {
            pending = update
            return .coalesced
        }
        if let lastPublished, now - lastPublished < window {
            pending = update
            return .scheduleFlush(after: window - (now - lastPublished))
        }
        lastPublished = now
        return .publish(update)
    }

    /// The window ended: the held roster, if any, to publish now.
    public mutating func flush(at now: ContinuousClock.Instant) -> Update? {
        guard let update = pending else { return nil }
        pending = nil
        lastPublished = now
        return update
    }

    /// A roster that must show now. Supersedes any held one.
    public mutating func publishImmediately(_ update: Update, at now: ContinuousClock.Instant) -> Update {
        pending = nil
        lastPublished = now
        return update
    }
}
