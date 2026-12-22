import Foundation

/// Routing and availability for the side terminal's keyboard key row.
///
/// The side panel can display either the conversation's agent pane or a plain shared shell
/// (`pane.list`). Every key must land on the selected terminal — never falling back to the
/// agent when a shell is selected or has disappeared — and Return must send a terminal key,
/// never submit or clear the chat reply draft.
public struct SideTerminalKeyRouter: Sendable {
    public enum Target: Equatable, Sendable {
        case agent(paneID: String, mode: InputMode)
        case shell(paneID: String)
        case unavailable
    }

    public enum JumpTarget: Equatable, Sendable {
        case agent
        case shell(paneID: String)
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
        // The side panel drives the live terminal, never the chat composer, so blocked/menu
        // or unmanaged panes route as `.rawKeys` just like the full-screen Terminal tab.
        return .agent(paneID: agentPaneID, mode: router.mode(for: agent, inChat: false))
    }

    /// Whether key caps (other than local jump-to-latest) accept taps.
    public func isInputEnabled(target: Target, agentInputBusy: Bool) -> Bool {
        switch target {
        case .unavailable: return false
        case .shell: return true
        case .agent: return !agentInputBusy
        }
    }

    /// Which terminal Jump-to-latest scrolls, or `nil` when the row is unavailable.
    public func jumpTarget(for target: Target) -> JumpTarget? {
        switch target {
        case .unavailable: return nil
        case .agent: return .agent
        case .shell(let paneID): return .shell(paneID: paneID)
        }
    }

    /// Plans the wire send for a side-terminal key tap. Never produces `.prompt`.
    public func plan(_ press: KeyPress, target: Target, agentInputBusy: Bool = false) -> InputPlan {
        guard isInputEnabled(target: target, agentInputBusy: agentInputBusy) else {
            return .refused(reason: "terminal unavailable")
        }
        let action: InputAction
        switch press {
        case .named(let key): action = .key(key)
        case .rawSequence(let sequence): action = .rawSequence(sequence)
        }
        switch target {
        case .unavailable:
            return .refused(reason: "terminal unavailable")
        case .shell(let paneID):
            return router.plan(action: action, pane: paneID, mode: .rawKeys)
        case .agent(let paneID, let mode):
            return router.plan(action: action, pane: paneID, mode: mode)
        }
    }
}
