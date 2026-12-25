import Foundation

/// Routing and availability for the side terminal's keyboard key row.
///
/// The side panel can display either the conversation's agent pane or a plain shared shell
/// (`pane.list`). Every key must land on the selected terminal — never falling back to the
/// agent when a shell is selected or has disappeared — and Return must send a terminal key,
/// never submit or clear the chat reply draft.
public struct SideTerminalKeyRouter: Sendable {
    public enum Target: Equatable, Sendable {
        case agent(paneID: String)
        case shell(paneID: String)
        case unavailable
    }

    public enum KeyPress: Equatable, Sendable {
        case named(String)
        case rawSequence(String)
    }

    private let router = InputRouter()

    public init() {}

    /// Resolves which terminal the side key row drives.
    public func target(
        selectedShellPaneID: String?,
        resolvedShellPaneID: String?,
        shellExited: Bool,
        agentPaneID: String,
        agent: AgentInfo?,
        actsAsGuest: Bool
    ) -> Target {
        guard !actsAsGuest else { return .unavailable }
        if selectedShellPaneID != nil {
            guard let shellPaneID = resolvedShellPaneID, !shellExited else {
                return .unavailable
            }
            return .shell(paneID: shellPaneID)
        }
        guard agent?.archived == nil,
              agent?.guestRunning != false,
              agent?.isHibernated != true else {
            return .unavailable
        }
        return .agent(paneID: agentPaneID)
    }

    /// Whether key caps (other than local jump-to-latest) accept taps.
    public func isInputEnabled(target: Target, agentInputBusy: Bool) -> Bool {
        switch target {
        case .unavailable: return false
        case .shell: return true
        case .agent: return !agentInputBusy
        }
    }

    /// Plans the raw byte send for a side-shell key tap. Agent presses go straight to the
    /// host's agent send path rather than being planned here.
    public func plan(_ press: KeyPress, target: Target, agentInputBusy: Bool = false) -> InputPlan {
        guard isInputEnabled(target: target, agentInputBusy: agentInputBusy) else {
            return .refused(reason: "terminal unavailable")
        }
        guard case .shell(let paneID) = target else {
            return .refused(reason: "terminal unavailable")
        }
        let action: InputAction
        switch press {
        case .named(let key): action = .key(key)
        case .rawSequence(let sequence): action = .rawSequence(sequence)
        }
        return router.plan(action: action, pane: paneID, mode: .rawKeys)
    }
}
