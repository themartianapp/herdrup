import Foundation
import SwiftUI
import Combine
import ActivityKit
import HerdrKit

/// Owns the single agent-session Live Activity: starts it when a session connects,
/// updates it as the agent list changes, ends it on disconnect. Every entry point is
/// a no-op when the user has Live Activities turned off (Settings) or the platform
/// can't run them, so callers never have to guard.
///
/// A singleton (like `PushCenter.shared`) because two layers drive it: `RootView`
/// starts/ends it around connect/disconnect, while the agents list view pushes status
/// updates — neither owns the other, so they share this.
@MainActor
final class LiveActivityController: ObservableObject {
    static let shared = LiveActivityController()
    private init() {}

    private var activity: Activity<AgentActivityAttributes>?

    /// The tracked activity ONLY while it is still live.
    ///
    /// SWIPING THE BANNER AWAY ON THE LOCK SCREEN ENDS IT. ActivityKit leaves our
    /// reference in place with `activityState == .dismissed`, and `update` on a
    /// dismissed activity is silently dropped — so the plain `activity != nil` check in
    /// `start` reported "one is already live", pushed a state nobody would ever see,
    /// and returned. The banner stayed gone for the rest of the process's life, and the
    /// only way back was force-quitting the app. Every decision about whether one
    /// exists goes through this.
    ///
    /// `.stale` COUNTS AS LIVE. A stale activity is still on screen and an update is
    /// the documented cure for it; treating it as death would forget a visible banner
    /// and then mint a second one beside it. Only `.dismissed` and `.ended` are dead.
    ///
    /// The widget no longer RENDERS anything stale-specific. It used to, and none of it
    /// could appear: `staleDate` is nil here by the decision recorded in `start`, and
    /// the daemon's APNs payload carries no `stale-date` either, so `context.isStale`
    /// was always false. This branch still admits `.stale` because ActivityKit may set
    /// that state for reasons of its own, and a live banner must not be duplicated.
    private var liveActivity: Activity<AgentActivityAttributes>? {
        guard let activity else { return nil }
        switch activity.activityState {
        case .active, .stale: return activity
        default: return nil
        }
    }

    /// Whether an OS activity can still be updated, for the reclaim path. Same rule as
    /// `liveActivity`, applied to somebody else's reference.
    private static func isLive(_ activity: Activity<AgentActivityAttributes>) -> Bool {
        switch activity.activityState {
        case .active, .stale: return true
        default: return false
        }
    }

    /// The current activity's APNs push token (hex), or nil when there is no activity / no token
    /// yet. RootView observes this and registers it with the server so the widget can update in
    /// the BACKGROUND. Published because the token arrives asynchronously after `start`.
    @Published private(set) var pushToken: String?

    /// Watches `activity.pushTokenUpdates`; cancelled/replaced whenever the activity changes.
    private var tokenTask: Task<Void, Never>?

    /// The host the session is for, remembered from `start` so `update` can mint a
    /// REPLACEMENT after the reader swipes the banner away. `hostLabel` is a static
    /// attribute, so a new activity needs it and there is no other way to recover it
    /// mid-session. Cleared by `end`, which is what keeps a disconnected session from
    /// resurrecting its banner.
    private var hostLabel: String?

    /// Whether the system currently permits Live Activities (user toggle + capability).
    private var enabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    /// Start the session activity for `hostLabel`, or — if one is already live (e.g. a
    /// reconnect kept it) — just push the new state. Idempotent: never stacks a second
    /// banner for one session.
    func start(hostLabel: String, state: AgentActivityAttributes.ContentState) {
        guard enabled else { return }
        // ActivityKit PERSISTS activities across app launches: after a kill + relaunch our
        // `activity` is nil while an OS activity may still be live. Reclaim it before starting
        // so we never orphan one and stack a second banner — but ONLY if it is for the SAME
        // host. `hostLabel` is a static attribute we cannot update, so a reclaimed activity
        // from a different machine would keep showing the wrong host. End every activity we
        // are not keeping (wrong host, or leftover orphans).
        if liveActivity == nil {
            // Drop a dismissed or ended reference before looking: it is not coming back,
            // and keeping it is what made a swiped-away banner permanent.
            activity = nil
            // THE SWEEP SEES EVERYTHING; only the RECLAIM is filtered. A non-active
            // activity is not necessarily off screen — an `.ended` one lingers for up to
            // four hours under the default dismissal policy, and a `.stale` one until it
            // is updated — so filtering before the sweep would leave a visible banner
            // neither adopted nor ended, and the fresh mint would sit beside it.
            let existing = Activity<AgentActivityAttributes>.activities
            activity = existing.first {
                $0.attributes.hostLabel == hostLabel && Self.isLive($0)
            }
            let keep = activity?.id
            if existing.contains(where: { $0.id != keep }) {
                Task {
                    for a in existing where a.id != keep {
                        await a.end(nil, dismissalPolicy: .immediate)
                    }
                }
            }
        }
        self.hostLabel = hostLabel
        if liveActivity != nil { observePushToken(); update(state); return }
        let attributes = AgentActivityAttributes(hostLabel: hostLabel)
        do {
            // pushType: .token so ActivityKit issues a per-activity push token — the server uses
            // it to update the widget in the BACKGROUND (locked / app closed). Foreground updates
            // still go through update() directly.
            //
            // staleDate IS DELIBERATELY nil. A stale window only says something true if
            // something re-pushes inside it; the only caller of update() is
            // `.onChange(of: fullList)`, AgentList is Equatable, and no timer or heartbeat
            // re-pushes anywhere in this client. A 90s window therefore marked a HEALTHY,
            // stable roster — one agent blocked, waiting for you, the state this activity
            // exists for — as "stale", and the widget then asserted the host was unreachable
            // while the app was connected in the foreground. Until a real liveness signal
            // drives it, this claims nothing.
            activity = try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: state, staleDate: nil),
                pushType: .token
            )
            observePushToken()
        } catch {
            // request() can throw (activities disabled mid-call, too many active).
            // Non-fatal — the app is fully usable without the Live Activity.
            activity = nil
        }
    }

    /// Watch the current activity's push-token stream and publish the latest token as hex, so
    /// RootView can register it with the server for background updates. Re-entrant: cancels any
    /// prior watch first (a reclaimed activity across relaunch re-issues its token here too).
    private func observePushToken() {
        tokenTask?.cancel()
        guard let activity else { setPushToken(nil); return }
        tokenTask = Task { [weak self] in
            for await data in activity.pushTokenUpdates {
                self?.setPushToken(data.map { String(format: "%02x", $0) }.joined())
            }
        }
    }

    /// `@Published` announces every write, also one of the same value, and RootView observes this
    /// controller: without an activity each roster change wrote nil again and drew the whole app twice.
    private func setPushToken(_ token: String?) {
        if pushToken != token { pushToken = token }
    }

    /// Mint a replacement if the banner is gone, and do NOTHING otherwise.
    ///
    /// Called on every roster poll, which is the only signal that arrives while a herd
    /// stands still — and standing still with one agent blocked is precisely the state
    /// this activity exists for, so recovery cannot hang off `.onChange(of: fullList)`
    /// alone. It deliberately does not push content when one IS live: ActivityKit
    /// throttles frequent updates, and re-sending an unchanged state every five seconds
    /// would spend that budget for nothing.
    func recoverIfEnded(_ state: AgentActivityAttributes.ContentState) {
        guard enabled, liveActivity == nil, hostLabel != nil else { return }
        update(state)
    }

    /// Push a new state to the live activity, if one is still live. A dismissed
    /// activity is forgotten here too, so the next `start` mints a fresh one instead of
    /// pushing into a banner the reader has already swiped away.
    func update(_ state: AgentActivityAttributes.ContentState) {
        guard let activity = liveActivity else {
            // Stop watching the dead activity's token and stop publishing it: the
            // re-mint below issues a fresh one, and `RootView` registers whatever this
            // publishes with the server.
            tokenTask?.cancel()
            tokenTask = nil
            setPushToken(nil)
            self.activity = nil
            // A DISMISSED banner comes back on the next roster change rather than only
            // on the next reconnect. Swiping it away is not "stop watching this
            // machine" — the session is still live and the app still has something to
            // report — and before this the only cure was force-quitting the app.
            // Guarded by `hostLabel`, which `end` clears, so a session that really did
            // disconnect stays gone.
            if let hostLabel { start(hostLabel: hostLabel, state: state) }
            return
        }
        // staleDate nil for the same reason as in `start`: nothing re-pushes on a cadence,
        // so an elapsed window would mean "the roster did not change", not "the host is gone".
        Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
    }

    /// End and clear the activity immediately (on disconnect / sign-out). Ends EVERY
    /// activity of this type, not just the tracked one, so an orphan left by a prior
    /// process (killed mid-session) can't survive as a stuck banner.
    func end() {
        tokenTask?.cancel()
        tokenTask = nil
        setPushToken(nil)
        activity = nil
        hostLabel = nil
        Task {
            for a in Activity<AgentActivityAttributes>.activities {
                await a.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    // MARK: - Mapping HerdrKit → the shared content state

    /// Copy `AgentList.activityContent` into the activity's own state type. THIS FUNCTION
    /// DECIDES NOTHING, deliberately.
    ///
    /// It used to derive the headline here, first as `rows.min { $0.group.rawValue < ... }`
    /// (the roster's section order answering a different question, which put a red Stopped dot
    /// over a summary reading "N working") and then, after that rule moved to HerdrKit, as a
    /// single `list.activityLead` call. A reviewer showed the second version was barely better
    /// than the first: nothing in the repo executes this function, no test target can see
    /// `App/`, and so the ONE-LINE REVERT back to the buggy expression restored the shipped
    /// defect in full and passed all 446 tests. Pinning the helper was not pinning the path.
    ///
    /// Every decision therefore moved into `activityContent`, where a test does execute it.
    /// What is left here is a field copy, and the one remaining judgement — an unknown status
    /// word — resolves the way the rest of this stack resolves it, toward surfacing rather
    /// than sinking. A cross-target test asserts HerdrKit can only ever emit the four words
    /// this enum accepts, so the fallback is unreachable rather than merely unlikely.
    static func state(from list: AgentList) -> AgentActivityAttributes.ContentState {
        let c = list.activityContent
        return AgentActivityAttributes.ContentState(
            headline: c.headline,
            status: AgentActivityAttributes.Status(rawValue: c.statusWord) ?? .needsYou,
            needsYouCount: c.needsYouCount,
            unconfirmedCount: c.unconfirmedCount,
            workingCount: c.workingCount,
            totalCount: c.totalCount,
            workingSince: c.workingSinceUnixSeconds,
            blockedSince: c.blockedSinceUnixSeconds,
            agentID: c.agentID,
            updatedAt: Date().timeIntervalSince1970,
            rows: c.rows.map { row in
                AgentActivityRow(
                    id: row.id,
                    name: row.name,
                    harness: row.harness,
                    context: row.context,
                    status: AgentActivityAttributes.Status(rawValue: row.statusWord) ?? .needsYou,
                    unconfirmed: row.unconfirmed,
                    since: row.sinceUnixSeconds
                )
            }
        )
    }

    /// The state shown at connect, before the first agent list arrives.
    static var connecting: AgentActivityAttributes.ContentState {
        .init(headline: "Connecting…", status: .idle, needsYouCount: 0, workingCount: 0, totalCount: 0, workingSince: nil)
    }
}

#if DEBUG
/// The widget gallery's REAL activity, for its Lock Screen shot: the system draws it on its own
/// glass, which the gallery's stand-in cards only approximate. Requested directly as a LOCAL
/// activity (no push token: a simulator test build has no push entitlement, and that request
/// threw silently through `LiveActivityController`, leaving the shot empty). The outcome is
/// printed on screen so the test reports why no card shows instead of an empty Lock Screen.
/// `HERDR_WIDGET_ACTIVITY=end` clears every activity, so no later test runs under a banner.
struct WidgetActivityProbe: View {
    @State private var outcome = "…"

    var body: some View {
        Text("activity: \(outcome)")
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
            .padding(6)
            .accessibilityIdentifier("widget-activity-outcome")
            .task { outcome = await run() }
    }

    private func run() async -> String {
        for a in Activity<AgentActivityAttributes>.activities {
            await a.end(nil, dismissalPolicy: .immediate)
        }
        if UITestConfig.environment["HERDR_WIDGET_ACTIVITY"] == "end" { return "ended" }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return "disabled" }
        guard let sample = WidgetGallery.lockScreenSample else { return "no sample" }
        do {
            _ = try Activity.request(
                attributes: AgentActivityAttributes(hostLabel: "tower"),
                content: ActivityContent(state: sample, staleDate: nil),
                pushType: nil
            )
            return "started"
        } catch {
            return "failed: \(error)"
        }
    }
}
#endif
