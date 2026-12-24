import HerdrKit
import SwiftUI
import UIKit

/// Manages Settings › AI apps state: connection list, rename, revoke, and per-machine agent editing.
@MainActor
final class McpSettingsModel: ObservableObject {
    @Published private(set) var connections: [McpConnection] = []
    @Published private(set) var loading = false
    @Published private(set) var loadError: String?
    @Published private(set) var busyCID: String?
    @Published var actionError: String?

    private let backend: any McpConnectBackend
    private var refreshSeq = 0

    init(backend: any McpConnectBackend) {
        self.backend = backend
    }

    var sortedConnections: [McpConnection] {
        McpConnectModel.sortConnections(connections)
    }

    func clear() {
        refreshSeq &+= 1
        connections = []
        loading = false
        loadError = nil
        busyCID = nil
        actionError = nil
    }

    func refresh() async {
        refreshSeq &+= 1
        let seq = refreshSeq
        loading = true
        loadError = nil
        do {
            let list = try await backend.listConnections()
            guard seq == refreshSeq else { return }
            connections = list
            loading = false
        } catch {
            guard seq == refreshSeq else { return }
            loading = false
            loadError = "Couldn't load connections: \(McpConnectModel.describeError(error))"
        }
    }

    func rename(_ connection: McpConnection, to newLabel: String) async -> Bool {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= McpConnectModel.maxLabelCount else {
            actionError = "Enter a label (1 to 64 characters)."
            return false
        }
        busyCID = connection.cid
        actionError = nil
        do {
            try await backend.renameConnection(cid: connection.cid, label: trimmed)
            busyCID = nil
            await refresh()
            return true
        } catch {
            busyCID = nil
            actionError = McpConnectModel.describeError(error)
            return false
        }
    }

    func revoke(_ connection: McpConnection) async {
        busyCID = connection.cid
        actionError = nil
        do {
            try await backend.revokeConnection(cid: connection.cid, machines: connection.machines)
            busyCID = nil
            await refresh()
        } catch {
            busyCID = nil
            actionError = McpConnectModel.describeError(error)
        }
    }

    func loadEditState(for connection: McpConnection) async -> [McpMachineGrantEditState] {
        await backend.loadGrantEditState(machines: connection.machines)
    }

    func saveAgents(grantID: String, machineID: String, targets: [McpAgentTarget]) async throws {
        try await backend.updateGrantAgents(grantID: grantID, machineID: machineID, targets: targets)
    }
}

/// Settings › AI apps: copyable remote MCP URL (`https://mcp.herdrup.app/mcp`) and the
/// account's connected AI apps per machine with Edit agents, Rename, and Revoke.
struct McpSettingsView: View {
    @ObservedObject private var account = HerdrUpAccount.shared
    @ObservedObject private var router = McpConnectRouter.shared
    @StateObject private var model: McpSettingsModel
    @State private var copiedURL = false
    @State private var renameTarget: McpConnection?
    @State private var renameText = ""
    @State private var revokeTarget: McpConnection?
    @State private var editAgentsTarget: McpConnection?
    @State private var showSignIn = false

    init() {
        let backend: any McpConnectBackend
        #if DEBUG
        if let mock = McpConnectRouter.shared.mockAPI {
            backend = mock
        } else {
            backend = LiveMcpConnectBackend(
                coordinator: McpConnectRouter.shared.coordinator,
                session: HerdrUpAccount.shared.session
            )
        }
        #else
        backend = LiveMcpConnectBackend(
            coordinator: McpConnectRouter.shared.coordinator,
            session: HerdrUpAccount.shared.session
        )
        #endif
        _model = StateObject(wrappedValue: McpSettingsModel(backend: backend))
    }

    private var offered: Bool {
        account.health?.offers(AccountHealth.mcpConnections) == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.screenInset) {
            if account.healthFailed && account.health == nil {
                offlineSection
            } else if account.health != nil && !offered {
                unavailableSection
            } else if !account.signedIn {
                signedOutSection
            } else {
                remoteURLSection
                connectionsSection
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-mcp-view")
        .task {
            await account.loadHealth()
            if account.signedIn && offered {
                await model.refresh()
            }
        }
        .onChange(of: account.signedIn) { _, signedIn in
            if signedIn {
                showSignIn = false
                Task {
                    await account.loadHealth()
                    if offered { await model.refresh() }
                }
            } else {
                model.clear()
                renameTarget = nil
                renameText = ""
                revokeTarget = nil
                editAgentsTarget = nil
            }
        }
        .onChange(of: router.connectionsVersion) { _, _ in
            if account.signedIn && offered {
                Task { await model.refresh() }
            }
        }
        .alert("Rename connection", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("Connection name", text: $renameText)
            Button("Save") {
                guard let target = renameTarget else { return }
                let text = renameText
                renameTarget = nil
                Task { _ = await model.rename(target, to: text) }
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        } message: {
            Text("Choose a label (1 to 64 characters).")
        }
        .confirmationDialog(
            revokeTarget.map { $0.isEnded ? "Remove \($0.label)?" : "Revoke \($0.label)?" } ?? "",
            isPresented: Binding(
                get: { revokeTarget != nil },
                set: { if !$0 { revokeTarget = nil } }
            ),
            titleVisibility: .visible,
            presenting: revokeTarget
        ) { conn in
            Button(conn.isEnded ? "Remove" : "Revoke", role: .destructive) {
                revokeTarget = nil
                Task { await model.revoke(conn) }
            }
            Button("Cancel", role: .cancel) { revokeTarget = nil }
        } message: { conn in
            Text(conn.isEnded
                ? "This removes \(conn.label) and cleans up any remaining machine grants."
                : "This immediately cuts \(conn.label)'s access on your machines and closes active sessions.")
        }
        .sheet(item: $editAgentsTarget) { conn in
            McpEditAgentsSheet(connection: conn, model: model) {
                editAgentsTarget = nil
                Task { await model.refresh() }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showSignIn) {
            NavigationStack {
                ScrollView {
                    HerdrUpAccountContent(account: account)
                        .padding(DesignTokens.Space.screenInset)
                }
                .background(Palette.ground.ignoresSafeArea())
                .navigationTitle("HerdrUp account")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { showSignIn = false }
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
    }

    // MARK: - Sections

    private var remoteURLSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            Text("CONNECT AN AI APP")
                .font(Typography.microLabel)
                .foregroundStyle(Palette.textFaint)
                .padding(.horizontal, DesignTokens.Space.stackTight)

            neutralCard {
                VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
                    HStack(spacing: DesignTokens.Space.stackMedium) {
                        Text(McpConnectModel.remoteURL)
                            .font(Typography.machine(13))
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("settings-mcp-url")
                        Spacer(minLength: DesignTokens.Space.stackSmall)
                        Button(copiedURL ? "Copied" : "Copy") {
                            UIPasteboard.general.string = McpConnectModel.remoteURL
                            copiedURL = true
                            Task {
                                try? await Task.sleep(for: .seconds(2))
                                copiedURL = false
                            }
                        }
                        .buttonStyle(.capsule(.secondary, .compact))
                        .accessibilityIdentifier("settings-mcp-copy-url")
                    }
                    Text("Add as a custom connector in Claude or ChatGPT, then approve in HerdrUp when asked.")
                        .font(Typography.app(13))
                        .foregroundStyle(Palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(DesignTokens.Space.screenInset)
            }
        }
    }

    private var connectionsSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            HStack {
                Text("CONNECTED AI APPS")
                    .font(Typography.microLabel)
                    .foregroundStyle(Palette.textFaint)
                Spacer()
                if model.loading {
                    Spinner(diameter: 12, lineWidth: 1.5)
                }
            }
            .padding(.horizontal, DesignTokens.Space.stackTight)

            if let actionError = model.actionError {
                FieldErrorLine(actionError)
                    .accessibilityIdentifier("settings-mcp-action-error")
            }

            if let loadError = model.loadError {
                neutralCard {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
                        Text(loadError)
                            .font(Typography.app(13))
                            .foregroundStyle(Palette.textDim)
                        Button("Retry") {
                            Task { await model.refresh() }
                        }
                        .buttonStyle(.capsule(.secondary, .compact))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DesignTokens.Space.screenInset)
                }
            } else if model.sortedConnections.isEmpty && !model.loading {
                neutralCard {
                    Text("No AI apps connected yet.")
                        .font(Typography.app(14))
                        .foregroundStyle(Palette.textFaint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(DesignTokens.Space.screenInset)
                }
            } else {
                VStack(spacing: DesignTokens.Space.stackMedium) {
                    ForEach(model.sortedConnections) { conn in
                        connectionCard(conn)
                    }
                }
            }
        }
    }

    private func connectionCard(_ conn: McpConnection) -> some View {
        let busy = model.busyCID == conn.cid
        let ended = conn.isEnded
        let statusText = ended ? McpConnectModel.formatEndReason(conn.endReason) : "Active"
        let timeText = ended
            ? "Ended \(McpConnectModel.formatRelativeTime(timestampMs: conn.endedMs ?? conn.lastUsedMs))"
            : "Last used \(McpConnectModel.formatRelativeTime(timestampMs: conn.lastUsedMs > 0 ? conn.lastUsedMs : conn.createdMs))"

        return neutralCard {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
                HStack(alignment: .center, spacing: DesignTokens.Space.stackSmall) {
                    Text(conn.label)
                        .font(Typography.app(15, .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    if !conn.clientName.isEmpty && conn.clientName != conn.label {
                        Text(conn.clientName)
                            .font(Typography.app(13))
                            .foregroundStyle(Palette.textFaint)
                            .lineLimit(1)
                    }
                    Spacer(minLength: DesignTokens.Space.stackSmall)
                    statusPill(statusText, active: !ended)
                }

                Text("\(McpConnectModel.formatConnectionMachines(conn.machines)) · \(timeText)")
                    .font(Typography.app(13))
                    .foregroundStyle(Palette.textDim)

                if conn.machines.count > 1 {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                        ForEach(conn.machines) { mach in
                            Text("\(mach.machineLabel) · \(mach.agentCount) \(mach.agentCount == 1 ? "agent" : "agents")")
                                .font(Typography.machine(12))
                                .foregroundStyle(Palette.textFaint)
                        }
                    }
                }

                HStack(spacing: DesignTokens.Space.stackMedium) {
                    if !ended {
                        Button("Agents") {
                            editAgentsTarget = conn
                        }
                        .buttonStyle(.capsule(.secondary, .compact))
                        .disabled(busy)
                        .accessibilityIdentifier("settings-mcp-agents-\(conn.cid)")

                        Button("Rename") {
                            renameText = conn.label
                            renameTarget = conn
                        }
                        .buttonStyle(.capsule(.secondary, .compact))
                        .disabled(busy)
                        .accessibilityIdentifier("settings-mcp-rename-\(conn.cid)")
                    }
                    Spacer()
                    Button(busy ? "Revoking…" : (ended ? "Remove" : "Revoke")) {
                        revokeTarget = conn
                    }
                    .buttonStyle(.capsule(.plain, .compact))
                    .disabled(busy)
                    .accessibilityIdentifier("settings-mcp-revoke-\(conn.cid)")
                }
            }
            .padding(DesignTokens.Space.screenInset)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-mcp-conn-\(conn.cid)")
    }

    private func statusPill(_ text: String, active: Bool) -> some View {
        HStack(spacing: DesignTokens.Space.stackSmall) {
            Circle()
                .fill(active ? Palette.done : Palette.textFaint)
                .frame(width: DesignTokens.Size.statusDot, height: DesignTokens.Size.statusDot)
            Text(text)
                .font(Typography.app(12, .medium))
                .foregroundStyle(Palette.textDim)
        }
        .padding(.horizontal, DesignTokens.Space.stackMedium)
        .padding(.vertical, DesignTokens.Space.stackTight)
        .background(Palette.ground, in: Capsule())
        .overlay(Capsule().stroke(Palette.hairline, lineWidth: 1))
    }

    private var signedOutSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            Text("CONNECT AN AI APP")
                .font(Typography.microLabel)
                .foregroundStyle(Palette.textFaint)
            neutralCard {
                HStack(spacing: DesignTokens.Space.stackLarge) {
                    Text("Sign in to your HerdrUp account to connect Claude, Grok or ChatGPT.")
                        .font(Typography.app(14))
                        .foregroundStyle(Palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: DesignTokens.Space.stackSmall)
                    Button("Sign in") { showSignIn = true }
                        .buttonStyle(.capsule(.secondary, .compact))
                }
                .padding(DesignTokens.Space.screenInset)
            }
        }
    }

    private var offlineSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            Text("CONNECT AN AI APP")
                .font(Typography.microLabel)
                .foregroundStyle(Palette.textFaint)
            neutralCard {
                HStack(spacing: DesignTokens.Space.stackLarge) {
                    Text("Couldn't reach the HerdrUp account service. Check your connection.")
                        .font(Typography.app(14))
                        .foregroundStyle(Palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: DesignTokens.Space.stackSmall)
                    Button("Retry") {
                        Task {
                            await account.loadHealth()
                            if account.signedIn && offered { await model.refresh() }
                        }
                    }
                    .buttonStyle(.capsule(.secondary, .compact))
                }
                .padding(DesignTokens.Space.screenInset)
            }
        }
    }

    private var unavailableSection: some View {
        neutralCard {
            Text("AI app connections are not enabled on this HerdrUp account service.")
                .font(Typography.app(14))
                .foregroundStyle(Palette.textDim)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(DesignTokens.Space.screenInset)
        }
    }

    private func neutralCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .stroke(Palette.hairline, lineWidth: 1)
            )
    }
}

/// Sheet for changing which agents an existing MCP connection can access on its machines
/// (`mcp.grant.list` -> edit -> `mcp.grant.update` in place on `herdr`).
struct McpEditAgentsSheet: View {
    let connection: McpConnection
    let model: McpSettingsModel
    let onDone: () -> Void

    @State private var states: [McpMachineGrantEditState] = []
    @State private var selections: [String: Set<String>] = [:]
    @State private var searchQuery = ""
    @State private var loading = true
    @State private var saving = false
    @State private var errorMessage: String?
    @FocusState private var searchFocused: Bool

    private var totalAgentCount: Int {
        states.reduce(0) { $0 + $1.agents.count }
    }

    private var editableStates: [McpMachineGrantEditState] {
        states.filter { $0.machineID != nil && $0.error == nil }
    }

    private var canSave: Bool {
        guard !loading && !saving && !editableStates.isEmpty else { return false }
        return editableStates.allSatisfy { !(selections[$0.id]?.isEmpty ?? true) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Edit agents · \(connection.label)")
                    .font(Typography.app(17, .semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                Spacer()
                Button("Close") { onDone() }
                    .buttonStyle(.capsule(.plain, .compact))
                    .disabled(saving)
            }
            .padding(.horizontal, DesignTokens.Space.rowLead)
            .padding(.vertical, DesignTokens.Space.stackLarge)
            Divider().overlay(Palette.hairline)

            if loading {
                VStack(spacing: DesignTokens.Space.stackLarge) {
                    Spacer()
                    Spinner(diameter: 20, lineWidth: 2)
                    Text("Loading machine grants…")
                        .font(Typography.app(14))
                        .foregroundStyle(Palette.textDim)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
                        if totalAgentCount > 8 {
                            InlineSearchField(
                                placeholder: "Search agents",
                                text: $searchQuery,
                                focus: $searchFocused,
                                identifierPrefix: "mcp-edit-search"
                            )
                        }
                        ForEach(states) { state in
                            machineEditCard(state)
                        }
                        Text("Changes apply live on your machines without re-authenticating \(connection.label).")
                            .font(Typography.app(13))
                            .foregroundStyle(Palette.textDim)
                        if let errorMessage {
                            FieldErrorLine(errorMessage)
                        }
                    }
                    .padding(DesignTokens.Space.rowLead)
                }
                .scrollDismissesKeyboard(.interactively)

                Divider().overlay(Palette.hairline)
                HStack(spacing: DesignTokens.Space.stackMedium) {
                    Button("Cancel") { onDone() }
                        .buttonStyle(.capsule(.secondary, .large, fullWidth: true))
                        .disabled(saving)
                    Button(saving ? "Saving…" : "Save") {
                        Task { await save() }
                    }
                    .buttonStyle(.capsule(.filled, .large, fullWidth: true, busy: saving))
                    .disabled(!canSave)
                    .accessibilityIdentifier("mcp-edit-save")
                }
                .padding(.horizontal, DesignTokens.Space.rowLead)
                .padding(.vertical, DesignTokens.Space.screenInset)
            }
        }
        .background(Palette.surface.ignoresSafeArea())
        .interactiveDismissDisabled(saving)
        .task {
            let loaded = await model.loadEditState(for: connection)
            states = loaded
            var initial: [String: Set<String>] = [:]
            for s in loaded {
                initial[s.id] = s.grantedTerminalIDs
            }
            selections = initial
            loading = false
        }
    }

    private func filteredAgents(for state: McpMachineGrantEditState) -> [McpConnectAgent] {
        state.agents.filter { $0.matches(query: searchQuery) }
    }

    private func machineEditCard(_ state: McpMachineGrantEditState) -> some View {
        let agents = filteredAgents(for: state)
        return VStack(spacing: 0) {
            HStack {
                Text(state.machineLabel)
                    .font(Typography.app(13, .medium))
                    .foregroundStyle(Palette.textDim)
                Spacer()
                if state.error == nil {
                    let count = selections[state.id]?.count ?? 0
                    Text("\(count) selected")
                        .font(Typography.machine(12))
                        .foregroundStyle(Palette.textFaint)
                }
            }
            .padding(.horizontal, DesignTokens.Space.stackLarge)
            .padding(.vertical, DesignTokens.Space.stackMedium)

            if let err = state.error {
                Divider().overlay(Palette.hairlineQuiet)
                Text(err)
                    .font(Typography.app(13))
                    .foregroundStyle(Palette.textFaint)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DesignTokens.Space.stackLarge)
            } else if agents.isEmpty {
                Divider().overlay(Palette.hairlineQuiet)
                Text(state.agents.isEmpty ? "No active agents on this machine." : "No matching agents.")
                    .font(Typography.app(13))
                    .foregroundStyle(Palette.textFaint)
                    .frame(maxWidth: .infinity)
                    .padding(DesignTokens.Space.stackLarge)
            } else {
                ForEach(agents) { agent in
                    Divider().overlay(Palette.hairlineQuiet)
                    let checked = selections[state.id]?.contains(agent.terminalID) == true
                    Button {
                        var set = selections[state.id] ?? []
                        if set.contains(agent.terminalID) { set.remove(agent.terminalID) }
                        else { set.insert(agent.terminalID) }
                        selections[state.id] = set
                    } label: {
                        HStack(spacing: DesignTokens.Space.stackMedium) {
                            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: DesignTokens.Size.check))
                                .foregroundStyle(checked ? Palette.brand : Palette.textFaint)
                            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                                Text(agent.name)
                                    .font(Typography.app(14))
                                    .foregroundStyle(Palette.text)
                                    .lineLimit(1)
                                if !agent.subtitle.isEmpty {
                                    Text(agent.subtitle)
                                        .font(Typography.app(12))
                                        .foregroundStyle(Palette.textFaint)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, DesignTokens.Space.stackLarge)
                        .padding(.vertical, DesignTokens.Space.stackMedium)
                        .frame(minHeight: DesignTokens.Size.topBarRow, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(saving)
                }
            }
        }
        .background(Palette.ground, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .stroke(Palette.hairline, lineWidth: 1)
        )
    }

    private func save() async {
        saving = true
        errorMessage = nil
        do {
            for state in editableStates {
                guard let machineID = state.machineID else { continue }
                let selected = selections[state.id] ?? []
                if selected == state.grantedTerminalIDs { continue }
                let targets = McpConnectModel.selectedGrantTargets(
                    existing: state.grantedTargets,
                    agents: state.agents,
                    selected: selected
                )
                try await model.saveAgents(grantID: state.grantID, machineID: machineID, targets: targets)
            }
            saving = false
            onDone()
        } catch {
            saving = false
            errorMessage = McpConnectModel.describeError(error)
        }
    }
}
