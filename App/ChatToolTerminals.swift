import HerdrKit
import SwiftUI
import UIKit

private struct TerminalHostKey: EnvironmentKey {
    static let defaultValue = ""
}

extension EnvironmentValues {
    /// Same host + named-session scope used by the home screen's Terminals list.
    var chatTerminalHost: String {
        get { self[TerminalHostKey.self] }
        set { self[TerminalHostKey.self] = newValue }
    }
}

/// The picker lists only user-opened shells. Never enumerate daemon panes: those
/// include agent sessions and transient sign-in terminals owned by the app.
struct ChatToolTerminals<AgentTerminal: View>: View {
    @Binding var selected: SavedTerminal.ID?
    let client: HerdrClient
    let agentPaneID: String
    let agent: AgentInfo?
    let isForeground: Bool
    let wasBackgrounded: Bool
    let wantsTerminalKeyFocus: Bool
    let collapseToken: Int
    let fontSize: CGFloat
    let predictiveEcho: String
    @Binding var ctrlArmed: Bool
    let onTerminalFocusRequest: () -> Void
    let onSwitchTerminal: () -> Void
    @ViewBuilder let agentTerminal: () -> AgentTerminal

    @Environment(\.chatTerminalHost) private var host
    @ObservedObject private var terminals = SavedTerminalsStore.shared
    @State private var creating = false
    @State private var failure: String?
    @State private var copied: String?

    private var canShare: Bool {
        guard let agent, !client.actsAsGuest, !host.isEmpty else { return false }
        return agent.paneID == agentPaneID && agent.machineID == nil && agent.guestRunning == nil
            && agent.archived == nil && !agentPaneID.contains("/")
    }

    var body: some View {
        let shells = canShare ? terminals.terminals(host: host) : []
        let shell = shells.first { $0.id == selected }
        let paneID = shell?.paneID ?? agentPaneID
        VStack(spacing: DesignTokens.Space.stackSmall) {
            HStack(spacing: DesignTokens.Space.stackMedium) {
                Menu {
                    Button { select(nil) } label: { Label("Agent", systemImage: "person") }
                        .accessibilityIdentifier("chat-tool-terminal-tab-agent")
                    ForEach(shells) { item in
                        Button { select(item.id) } label: {
                            Label(item.label, systemImage: selected == item.id ? "checkmark" : "terminal")
                        }
                        .accessibilityIdentifier("chat-tool-terminal-tab-" + item.paneID)
                    }
                } label: {
                    HStack(spacing: DesignTokens.Space.stackSmall) {
                        Text(shell?.label ?? "Agent").lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down")
                    }
                    .padding(.horizontal, DesignTokens.Space.stackLarge)
                    .frame(height: DesignTokens.Size.control)
                    .gramGlass(Capsule())
                }
                .accessibilityIdentifier("chat-tool-terminal-picker")
                Spacer(minLength: 0)
                Button {
                    UIPasteboard.general.string = paneID
                    copied = paneID
                } label: {
                    HStack(spacing: DesignTokens.Space.stackSmall) {
                        Text(paneID).font(Typography.machine(DesignTokens.Text.PillDetail.size))
                            .lineLimit(1).truncationMode(.middle)
                        Image(systemName: copied == paneID ? "checkmark" : "doc.on.doc")
                    }
                    .frame(height: DesignTokens.Size.topBarRow)
                }
                .accessibilityLabel("Copy pane ID \(paneID)")
                .accessibilityIdentifier("chat-tool-terminal-copy-pane-id")
                .disabled(selected != nil && shell == nil)
                .opacity(selected != nil && shell == nil ? 0 : 1)
                .task(id: copied) {
                    guard copied != nil else { return }
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { copied = nil }
                }
                if canShare {
                    Button { create() } label: {
                        Group {
                            if creating { ProgressView() } else { Image(systemName: "plus") }
                        }
                        .frame(width: DesignTokens.Size.control, height: DesignTokens.Size.control)
                        .gramGlass(Circle())
                    }
                    .accessibilityLabel("New shared terminal")
                    .accessibilityIdentifier("chat-tool-terminal-new")
                    .disabled(creating)
                }
            }
            .font(Typography.app(DesignTokens.Text.PillName.size, .medium))
            .buttonStyle(.plain)
            .padding(.horizontal, DesignTokens.Space.stackLarge)
            if let failure {
                Text(failure).font(Typography.app(DesignTokens.Text.PillDetail.size)).foregroundStyle(Palette.textDim)
            }
            if let shell {
                SharedShell(client: client, paneID: shell.paneID, isForeground: isForeground,
                            wasBackgrounded: wasBackgrounded, wantsFocus: wantsTerminalKeyFocus,
                            collapseToken: collapseToken, fontSize: fontSize, predictiveEcho: predictiveEcho,
                            ctrlArmed: $ctrlArmed, requestFocus: onTerminalFocusRequest)
                    .id(shell.id)
            } else if selected != nil {
                // Do not silently redirect input to the agent when a shared shell disappears.
                Button("Terminal unavailable · Back to Agent") { select(nil) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                agentTerminal()
            }
        }
    }

    private func select(_ id: SavedTerminal.ID?) {
        failure = nil
        guard selected != id else { return }
        onSwitchTerminal()
        selected = id
    }

    private func create() {
        guard canShare, !creating else { return }
        creating = true
        failure = nil
        let before = selected
        Task { @MainActor in
            defer { creating = false }
            do {
                let pane = try await client.splitPane(cwd: agent?.cwd, focus: false)
                let shell = terminals.add(paneID: pane, host: host)
                if selected == before && canShare { select(shell.id) }
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

/// The view identity changes with the saved terminal. No keyboard sender,
/// scroll position or history request is borrowed from the agent's pane.
private struct SharedShell: View {
    let client: HerdrClient
    let paneID: String
    let isForeground: Bool
    let wasBackgrounded: Bool
    let wantsFocus: Bool
    let collapseToken: Int
    let fontSize: CGFloat
    let predictiveEcho: String
    @Binding var ctrlArmed: Bool
    let requestFocus: () -> Void
    @State private var atTail = true
    @State private var history = TerminalHistoryPaging.hidden
    @State private var jump = 0
    @State private var older = 0
    @State private var exited = false

    var body: some View {
        LiveTerminalView(client: client, paneID: paneID, isForeground: isForeground,
                         sceneBackgrounded: wasBackgrounded, wantsTerminalKeyFocus: wantsFocus,
                         collapseToken: collapseToken, onTerminalFocusRequest: requestFocus,
                         onStreamEnded: { error in
                             if (error as? APIError)?.code == "pane_not_found" { exited = true }
                         }, jumpToTailToken: jump, onTailStateChange: { atTail = $0 },
                         onHistoryPagingChange: { history = $0 }, loadEarlierHistoryToken: older,
                         isAtTail: atTail, fontSize: fontSize, predictiveEcho: predictiveEcho,
                         controlArmed: $ctrlArmed)
            .accessibilityIdentifier("chat-tool-shell-terminal-surface")
            .padding(.horizontal, DesignTokens.Space.stackMedium)
            .overlay(alignment: .top) {
                if exited { Text("Terminal closed") }
                else { TerminalHistoryCapsule(state: history) { older += 1 } }
            }
            .overlay(alignment: .bottom) {
                if !atTail {
                    JumpToLatestButton(label: "Jump to latest output", identifier: "chat-tool-shell-jump-latest",
                                       regularGlass: true) { jump += 1 }
                }
            }
    }
}
