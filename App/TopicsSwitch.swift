import HerdrKit
import SwiftUI

// The owner's per-agent Topics switch (`agent.topics.set_enabled`, `agent_topics_switch`): an
// item in the agents list's long-press menu, next to Restart agent (proposal 3, owner pick
// 2026-11-22). Turning it on or off restarts the agent on (or off) the omp build with topics;
// the conversation and the name stay. Guests have no agents list, so they never see it.

/// One confirmed-or-pending switch: which agent, and whether topics go on or off.
struct TopicsSwitchRequest: Equatable {
    let paneID: String
    let title: String
    /// True: turn topics on.
    let enabled: Bool
    /// The agent was working when the menu opened: the confirmation offers to wait for it.
    var busy = false
    /// "Cancel pending switch": `enabled` is the agent's current state, which drops the
    /// switch herdr was holding for when the agent goes idle.
    var cancelsPending = false

    static func title(_ request: TopicsSwitchRequest) -> String {
        request.enabled ? "Turn on topics for \(request.title)?" : "Turn off topics for \(request.title)?"
    }

    static func message(_ request: TopicsSwitchRequest) -> String {
        let restart = request.enabled
            ? "herdr restarts it on the omp build with topics. Its conversation and name stay."
            : "herdr restarts it on the standard omp build. Its conversation and name stay; its topics stay saved."
        // A confirmation dialog's buttons carry no subtitle: the line under Switch now is here.
        return request.busy ? "\(request.title) is working. \(restart)\n\nSwitch now: Stops what it's doing" : restart
    }
}

/// The switch at work, or how it ended.
enum TopicsSwitchStatus: Equatable {
    case working(TopicsSwitchRequest)
    /// `changed` false: it already was so (for a cancel: herdr dropped the pending switch).
    case done(TopicsSwitchRequest, changed: Bool)
    /// herdr holds the switch until the agent finishes its turn (`scheduled`).
    case scheduled(TopicsSwitchRequest)
    /// Cancel pending switch found nothing pending: herdr had already applied (or dropped)
    /// it, so nothing was sent. `topicsEnabled` is the agent's state now.
    case noLongerPending(TopicsSwitchRequest, topicsEnabled: Bool?)
    case failed(TopicsSwitchRequest, String)

    /// How `agent.topics.set_enabled` answered `request`. A cancel sends the agent's current
    /// state, so `changed: false, scheduled: false` is herdr dropping the pending switch;
    /// `changed: true` means the agent did switch (to `request.enabled`), and is said so.
    init(_ request: TopicsSwitchRequest, _ result: AgentTopicsSwitched) {
        self = result.scheduled ? .scheduled(request) : .done(request, changed: result.changed)
    }

    var text: String {
        switch self {
        case .working(let request):
            if request.cancelsPending { return "Cancelling the pending topics switch for \(request.title)…" }
            return request.enabled ? "Restarting \(request.title) with topics…"
                                   : "Restarting \(request.title) without topics…"
        case .done(let request, let changed):
            if request.cancelsPending, !changed { return "Pending topics switch cancelled for \(request.title)." }
            if !changed { return request.enabled ? "Topics were already on for \(request.title)."
                                                 : "Topics were already off for \(request.title)." }
            return request.enabled ? "Topics are on for \(request.title)." : "Topics are off for \(request.title)."
        case .scheduled(let request):
            return "Topics will turn \(request.enabled ? "on" : "off") when \(request.title) finishes"
        case .noLongerPending(let request, let topicsEnabled):
            guard let topicsEnabled else { return "No topics switch is pending for \(request.title) any more." }
            return "The topics switch for \(request.title) already happened: topics are \(topicsEnabled ? "on" : "off")."
        case .failed(let request, let why):
            if request.cancelsPending { return "Couldn't cancel the pending switch: " + why }
            return (request.enabled ? "Couldn't turn on topics: " : "Couldn't turn off topics: ") + why
        }
    }

    var isWorking: Bool {
        if case .working = self { return true }
        return false
    }

    static func describe(_ error: Error) -> String {
        switch error as? AgentTopicsSwitchError {
        case .buildMissing?: return "this server has no omp build with topics."
        case .notOmp?: return "only omp agents have topics."
        case .guestForbidden?: return "only the owner can switch topics."
        case .directoryUnavailable?: return "the agent's folder is not available."
        case .notAdvertised?: return "this server has no Topics switch."
        case .other(let api)?: return api.message
        case nil: return "couldn't reach the server."
        }
    }
}

/// The Topics switch's progress and result as a `Notice`, 12 pt above the tab bar (the sidebar's
/// section bar on iPad), with a "Cancel" action while herdr holds a switch for when the agent
/// finishes. The home places it as a bottom safe-area inset, so the roster, Gram and Settings end
/// above it, and owns how long a result stays (`TerminalHomeView.expireTopicsSwitchResult`): each
/// tab has its own copy of the notice.
struct TopicsSwitchBanner: View {
    let status: TopicsSwitchStatus?
    /// Drops a switch herdr holds for when the agent finishes; nil where it cannot be cancelled.
    var onCancel: ((TopicsSwitchRequest) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let status {
                Notice(status.text, mark: mark(status), textIdentifier: "topics-switch-status", action: action(status))
                    .transition(AppMotion.noticeTransition(reduceMotion: reduceMotion))
            }
        }
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: status != nil)
        .onChange(of: status) { old, new in
            guard old != new, let new else { return }
            switch new {
            case .done: AppHaptics.notification(.success)
            case .failed: AppHaptics.notification(.error)
            case .working, .scheduled, .noLongerPending: break
            }
        }
    }

    private func mark(_ status: TopicsSwitchStatus) -> Notice.Mark {
        switch status {
        case .working: return .working
        case .done: return .status(.done)
        case .scheduled: return .status(.waiting)
        case .noLongerPending: return .status(.idle)
        case .failed: return .status(.died)
        }
    }

    private func action(_ status: TopicsSwitchStatus) -> Notice.Action? {
        guard case .scheduled(let request) = status, let onCancel else { return nil }
        return Notice.Action(title: "Cancel", identifier: "topics-switch-cancel") { onCancel(request) }
    }
}

/// A non-blocking result or progress line (desktop `.toast`): a `surface` card with a hairline at
/// `Radius.card`, one mark (a `StatusDot`, or the spinner while working), the words, and an action
/// in brand text, with an optional secondary one before it (Cancel beside a running capture's
/// Done). The caller places it (a bottom safe-area inset, so lists end above
/// it) and owns how long it stays; VoiceOver hears each new text announced. Blocking errors stay
/// alerts.
struct Notice: View {
    enum Mark: Equatable {
        case working
        case status(StatusDot.Status)
    }

    struct Action {
        let title: String
        var identifier: String?
        let run: () -> Void
    }

    let text: String
    var mark: Mark?
    /// The text's accessibility identifier, for UI tests that read it.
    var textIdentifier: String?
    var action: Action?
    /// Shown before `action`; only with one.
    var secondaryAction: Action?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ text: String, mark: Mark? = nil, textIdentifier: String? = nil, action: Action? = nil,
         secondaryAction: Action? = nil) {
        self.text = text
        self.mark = mark
        self.textIdentifier = textIdentifier
        self.action = action
        self.secondaryAction = secondaryAction
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        HStack(spacing: DesignTokens.Space.stackLarge) {
            if let mark {
                ZStack {
                    switch mark {
                    case .working:
                        Spinner(diameter: 12, lineWidth: 1.5).foregroundStyle(Palette.textDim)
                            .transition(AppMotion.badgeTransition(reduceMotion: reduceMotion))
                    case .status(let status):
                        StatusDot(status)
                            .transition(AppMotion.badgeTransition(reduceMotion: reduceMotion))
                    }
                }
                .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: mark)
            }
            Text(text)
                .font(Typography.app(DesignTokens.Text.PillDetail.size))
                .foregroundStyle(Palette.text)
                .contentTransition(AppMotion.allowed ? .opacity : .identity)
                .animation(AppMotion.fade(reduceMotion: reduceMotion), value: text)
                .lineSpacing(3)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(textIdentifier ?? "")
            if action != nil, let secondaryAction {
                Button(secondaryAction.title, action: secondaryAction.run)
                    .buttonStyle(.capsule(.text, .compact))
                    .transition(AppMotion.opacityTransition)
                    .accessibilityIdentifier(secondaryAction.identifier ?? "")
            }
            if let action {
                Button(action.title, action: action.run)
                    .buttonStyle(.capsule(.text, .compact))
                    .transition(AppMotion.opacityTransition)
                    .accessibilityIdentifier(action.identifier ?? "")
            }
        }
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: action != nil)
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: secondaryAction != nil)
        .padding(.leading, DesignTokens.Space.rowTrail)
        .padding(.trailing, action == nil ? DesignTokens.Space.rowTrail : DesignTokens.Space.stackSmall)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .background(shape.fill(Palette.surface))
        .overlay(shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.bottom, DesignTokens.Space.stackLarge)   // the gap to the tab bar below
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .onAppear { AccessibilityNotification.Announcement(text).post() }
        .onChange(of: text) { _, new in AccessibilityNotification.Announcement(new).post() }
    }
}
