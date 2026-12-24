import HerdrKit
import SwiftUI
import UIKit

/// Picks between the agent's pane and any plain-shell terminal on the machine's herdr session
/// (from `pane.list`, shared across desktop, web and iOS).
struct ChatToolTerminals<AgentTerminal: View>: View {
    @Binding var selected: String?
    let memoryKey: ChatToolsAgentKey
    let client: HerdrClient
    /// Passed by the pane, not read from the environment (see `TerminalPaneContent`).
    let sessionTerminals: SessionTerminalsStore?
    let agentGroups: AgentGroupsStore?
    let agentPaneID: String
    let agent: AgentInfo?
    let isForeground: Bool
    let wasBackgrounded: Bool
    let wantsTerminalKeyFocus: Bool
    let collapseToken: Int
    let fontSize: CGFloat
    let predictiveEcho: String
    let agentInputBusy: Bool
    @Binding var ctrlArmed: Bool
    let onTerminalFocusRequest: () -> Void
    let onSwitchTerminal: () -> Void
    let onAgentJumpToLatest: () -> Void
    let onAgentKey: (InputAction, @escaping (String?) -> Void) -> Void
    @ViewBuilder let agentTerminal: () -> AgentTerminal

    @State private var creating = false
    @State private var failure: String?
    @State private var copied: String?
    @State private var createdThisVisit: Set<String> = []
    @State private var shellExited = false
    @State private var shellJumpToTailToken = 0
    @State private var shellUserInputToken = 0
    @State private var shellInput = TerminalInputBox()
    @State private var shellKeyQueue = TerminalKeyQueue()
    @State private var resolvedOnScreenPaneID: String?

    private let keyRouter = SideTerminalKeyRouter()

    private var canShare: Bool {
        sessionTerminals?.canShare(for: agent, paneID: agentPaneID, client: client) ?? false
    }

    private var terminalListState: SideTerminalListState {
        guard let sessionTerminals else { return .unsupported }
        if !canShare {
            if agent == nil && !client.actsAsGuest && sessionTerminals.supported && !agentPaneID.contains("/") {
                return .pending
            }
            return .unsupported
        }
        return sessionTerminals.listState
    }

    private func scopedTerminals(from shells: [SessionTerminal]) -> SideTerminalScopeResult {
        guard canShare, case .loaded = terminalListState else {
            return SideTerminalScopeResult(
                visible: shells,
                hidden: [],
                scopingActive: false
            )
        }
        let owners = SideTerminalScope.owners(
            for: agent,
            folderDocument: agentGroups?.document,
            peers: sessionTerminals?.agentOwners ?? []
        )
        return SideTerminalScope.filter(
            shells,
            owners: owners,
            selectedPaneID: selected,
            pinnedPaneIDs: createdThisVisit
        )
    }

    var body: some View {
        let shells = canShare ? (sessionTerminals?.terminals ?? []) : []
        let scope = scopedTerminals(from: shells)
        let shell = shells.first { $0.paneID == selected }
        let paneID = shell?.paneID ?? agentPaneID
        let keyTarget = keyRouter.target(
            selectedShellPaneID: selected,
            resolvedShellPaneID: shell?.paneID,
            shellExited: shellExited,
            agentPaneID: agentPaneID,
            agent: agent,
            actsAsGuest: client.actsAsGuest
        )
        let isInputEnabled = keyRouter.isInputEnabled(target: keyTarget, agentInputBusy: agentInputBusy)
        // No gaps: the terminal runs from the picker row down to the key row.
        VStack(spacing: 0) {
            HStack(spacing: DesignTokens.Space.stackMedium) {
                Menu {
                    Button { select(nil) } label: { Label("Agent", systemImage: "person") }
                        .accessibilityIdentifier("chat-tool-terminal-tab-agent")
                    ForEach(scope.visible) { item in
                        Button { select(item.paneID) } label: {
                            Label(item.label, systemImage: selected == item.paneID ? "checkmark" : "terminal")
                        }
                        .accessibilityIdentifier("chat-tool-terminal-tab-" + item.paneID)
                    }
                    if scope.hasHidden {
                        Divider()
                        Menu {
                            ForEach(scope.hidden) { item in
                                Button { select(item.paneID) } label: {
                                    Label(item.label, systemImage: "terminal")
                                }
                                .accessibilityIdentifier("chat-tool-terminal-tab-" + item.paneID)
                            }
                        } label: {
                            Label("Show all (\(scope.hidden.count))", systemImage: "ellipsis.circle")
                        }
                        .accessibilityIdentifier("chat-tool-terminal-menu-show-all")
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
            .padding(.bottom, DesignTokens.Space.stackSmall)
            if let failure {
                Text(failure).font(Typography.app(DesignTokens.Text.PillDetail.size)).foregroundStyle(Palette.textDim)
            }
            if let shell {
                SharedShell(client: client, paneID: shell.paneID, isForeground: isForeground,
                            wasBackgrounded: wasBackgrounded, wantsFocus: wantsTerminalKeyFocus,
                            collapseToken: collapseToken, fontSize: fontSize, predictiveEcho: predictiveEcho,
                            externalJumpToTailToken: shellJumpToTailToken,
                            userInputToken: shellUserInputToken,
                            inputBox: shellInput,
                            ctrlArmed: $ctrlArmed, requestFocus: onTerminalFocusRequest,
                            onExited: {
                                shellExited = true
                                ctrlArmed = false
                            })
                    .id(shell.paneID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if selected != nil {
                if case .pending = terminalListState {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Do not silently redirect input to the agent while the shell list failed to load.
                    Button("Terminal unavailable · Back to Agent") { select(nil) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                agentTerminal()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            TerminalKeyRow(
                ctrlArmed: $ctrlArmed,
                isInputEnabled: isInputEnabled,
                isJumpToLatestEnabled: keyTarget != .unavailable,
                leadingPadding: DesignTokens.Space.stackLarge,
                trailingPadding: DesignTokens.Space.stackLarge,
                containerIdentifier: "chat-tool-terminal-keys",
                onKey: { sendKey(.named($0), target: keyTarget) },
                onRawSequence: { sendKey(.rawSequence($0), target: keyTarget) },
                onJumpToLatest: {
                    switch keyTarget {
                    case .agent: onAgentJumpToLatest()
                    case .shell: shellJumpToTailToken += 1
                    case .unavailable: break
                    }
                }
            )
            .background(Palette.groundMachine)
        }
        .onChange(of: terminalListState, initial: true) { _, state in
            reconcileRememberedTerminal(listState: state)
        }
        .onChange(of: selected) { _, newValue in
            shellExited = false
            shellJumpToTailToken = 0
            ctrlArmed = false
            shellKeyQueue.cancelPending()
            if resolvedOnScreenPaneID != newValue { resolvedOnScreenPaneID = nil }
            reconcileRememberedTerminal(listState: terminalListState)
        }
        .onChange(of: agentPaneID) { _, _ in
            createdThisVisit = []
        }
        .onChange(of: isForeground) { _, foreground in
            if !foreground {
                resolvedOnScreenPaneID = nil
                ctrlArmed = false
                createdThisVisit = []
            } else {
                reconcileRememberedTerminal(listState: terminalListState)
            }
        }
        .onChange(of: isInputEnabled) { _, enabled in
            if !enabled { ctrlArmed = false }
        }
        .onDisappear {
            resolvedOnScreenPaneID = nil
            ctrlArmed = false
            createdThisVisit = []
        }
    }

    private func sendKey(_ press: SideTerminalKeyRouter.KeyPress, target: SideTerminalKeyRouter.Target) {
        let plan = keyRouter.plan(press, target: target, agentInputBusy: agentInputBusy)
        if case .agent = target {
            guard case .refused = plan else {
                let action: InputAction
                switch press {
                case .named(let key): action = .key(key)
                case .rawSequence(let sequence): action = .rawSequence(sequence)
                }
                onAgentKey(action) { message in failure = message }
                return
            }
            return
        }
        switch plan {
        case .rawText(let targetPane, let text):
            shellUserInputToken += 1
            if shellInput.isAvailable(for: targetPane) {
                let receipt = shellInput.enqueue(text)
                Task { @MainActor in
                    do {
                        try await receipt.wait()
                        failure = nil
                    } catch PaneInputSender.DeliveryError.stopped where selected != targetPane {
                        // Switched away from this shell before ack.
                    } catch PaneInputSender.DeliveryError.cancelled {
                        // An earlier tap failed and its note already says so.
                    } catch {
                        failure = TerminalKeyQueue.failureMessage(for: error, cancelledLaterKeys: false)
                    }
                }
            } else {
                shellKeyQueue.enqueue(
                    operation: { try await client.sendText(pane: targetPane, text: text) },
                    onSuccess: { failure = nil },
                    onFailure: { _, message in failure = message }
                )
            }
        case .keys(let targetPane, let keys):
            shellUserInputToken += 1
            if shellInput.isAvailable(for: targetPane) {
                let receipt: PaneInputSender.DeliveryReceipt
                if let bytes = InputRouter.plainKeyBytes(for: keys) {
                    receipt = shellInput.enqueue(bytes)
                } else {
                    receipt = shellInput.enqueueBarrier {
                        try await client.sendKeys(pane: targetPane, keys: keys)
                    }
                }
                Task { @MainActor in
                    do {
                        try await receipt.wait()
                        failure = nil
                    } catch PaneInputSender.DeliveryError.stopped where selected != targetPane {
                        // Switched away from this shell before ack.
                    } catch PaneInputSender.DeliveryError.cancelled {
                        // An earlier tap failed and its note already says so.
                    } catch {
                        failure = TerminalKeyQueue.failureMessage(for: error, cancelledLaterKeys: false)
                    }
                }
            } else {
                shellKeyQueue.enqueue(
                    operation: { try await client.sendKeys(pane: targetPane, keys: keys) },
                    onSuccess: { failure = nil },
                    onFailure: { _, message in failure = message }
                )
            }
        case .refused, .prompt, .text:
            break
        }
    }

    private func select(_ id: String?) {
        failure = nil
        ChatToolsMemory.store.setSelectedTerminal(id, for: memoryKey)
        if let id, let sessionTerminals, sessionTerminals.terminals.contains(where: { $0.paneID == id }) {
            resolvedOnScreenPaneID = id
        } else {
            resolvedOnScreenPaneID = nil
        }
        guard selected != id else { return }
        onSwitchTerminal()
        selected = id
    }

    private func reconcileRememberedTerminal(listState: SideTerminalListState) {
        guard let current = selected else { return }
        let allowFallback = resolvedOnScreenPaneID != current
        switch ChatToolsMemory.store.resolveTerminal(
            for: memoryKey,
            listState: listState,
            allowFallbackToAgent: allowFallback
        ) {
        case .shell(let paneID):
            resolvedOnScreenPaneID = paneID
        case .fellBackToAgent:
            resolvedOnScreenPaneID = nil
            onSwitchTerminal()
            selected = nil
        case .agent, .awaitingList, .unavailable:
            break
        }
    }

    private func create() {
        guard canShare, let sessionTerminals, !creating else { return }
        creating = true
        failure = nil
        let before = selected
        let requestedCwd = agent?.cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cwd = (requestedCwd?.isEmpty == false) ? requestedCwd : nil
        Task { @MainActor in
            defer { creating = false }
            do {
                let shell: SessionTerminal
                var fellBackToDefaultFolder = false
                do {
                    shell = try await sessionTerminals.createTerminal(
                        client: client,
                        cwd: cwd,
                        focus: false
                    )
                } catch where cwd != nil && SideTerminalScope.isMissingDirectoryError(error) {
                    shell = try await sessionTerminals.createTerminal(
                        client: client,
                        cwd: nil,
                        focus: false
                    )
                    fellBackToDefaultFolder = true
                }
                createdThisVisit.insert(shell.paneID)
                if selected == before && canShare { select(shell.paneID) }
                if fellBackToDefaultFolder {
                    failure = "Agent's folder no longer exists; opened in the default folder."
                }
            } catch {
                failure = "\(error)"
            }
        }
    }
}

/// The view identity changes with the selected shell pane. No keyboard sender,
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
    let externalJumpToTailToken: Int
    let userInputToken: Int
    let inputBox: TerminalInputBox
    @Binding var ctrlArmed: Bool
    let requestFocus: () -> Void
    let onExited: () -> Void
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
                             if (error as? APIError)?.code == "pane_not_found" {
                                 exited = true
                                 onExited()
                             }
                         }, jumpToTailToken: jump + externalJumpToTailToken, onTailStateChange: { atTail = $0 },
                         onHistoryPagingChange: { history = $0 }, loadEarlierHistoryToken: older,
                         isAtTail: atTail, fontSize: fontSize, predictiveEcho: predictiveEcho,
                         inputBox: inputBox, controlArmed: $ctrlArmed,
                         userInputToken: userInputToken)
            .accessibilityIdentifier("chat-tool-shell-terminal-surface")
            .padding(.horizontal, DesignTokens.Space.stackTight)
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
