import HerdrKit
import SwiftUI

/// Drives the `herdrup://mcp-connect` approval sheet: loads the pending request and saved
/// owner machines' active agents, validates the human code and label, and submits approval or
/// denial through `McpConnectBackend`.
@MainActor
final class McpConnectSheetModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case signedOut
        case failed(String)
        case ready(McpConnectRequest)
    }

    let pending: PendingMcpConnect
    private let backend: any McpConnectBackend
    private let account: HerdrUpAccount
    private let onBusyChange: (Bool) -> Void
    private let onApproved: () -> Void
    private let onClose: () -> Void

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var machines: [McpConnectMachineAgents] = []
    @Published var code = "" {
        didSet {
            if code.count > 16 { code = String(code.prefix(16)); return }
            if problem != nil { problem = nil }
        }
    }
    @Published var label = "" {
        didSet {
            if label.count > McpConnectModel.maxLabelCount {
                label = String(label.prefix(McpConnectModel.maxLabelCount))
                return
            }
            if problem != nil { problem = nil }
        }
    }
    @Published var searchQuery = ""
    @Published var selected: Set<String> = []
    @Published private(set) var busy = false {
        didSet {
            if busy != oldValue {
                onBusyChange(busy)
            }
        }
    }
    @Published private(set) var ended = false
    @Published private(set) var problem: String?

    init(
        pending: PendingMcpConnect,
        backend: any McpConnectBackend,
        account: HerdrUpAccount = .shared,
        onBusyChange: @escaping (Bool) -> Void = { _ in },
        onApproved: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.pending = pending
        self.backend = backend
        self.account = account
        self.onBusyChange = onBusyChange
        self.onApproved = onApproved
        self.onClose = onClose
    }

    var totalAgentCount: Int {
        machines.reduce(0) { $0 + $1.agents.count }
    }

    /// Show a search bar when the agent list is long (matches brief requirement).
    var showsSearch: Bool { totalAgentCount > 8 }

    var filteredMachines: [McpConnectMachineAgents] {
        McpConnectModel.filterMachines(machines, query: searchQuery)
    }

    var canApprove: Bool {
        McpConnectModel.canApprove(
            code: code,
            label: label,
            selectedCount: selected.count,
            busy: busy,
            ended: ended
        )
    }

    func toggleAgent(machineID: String, terminalID: String) {
        guard !busy && !ended else { return }
        let key = McpConnectModel.agentSelectionKey(machineID: machineID, terminalID: terminalID)
        if selected.contains(key) {
            selected.remove(key)
        } else {
            selected.insert(key)
        }
    }

    func isSelected(machineID: String, terminalID: String) -> Bool {
        selected.contains(McpConnectModel.agentSelectionKey(machineID: machineID, terminalID: terminalID))
    }

    func handleSignedOut() {
        machines = []
        code = ""
        label = ""
        searchQuery = ""
        selected = []
        busy = false
        ended = false
        problem = nil
        phase = .signedOut
    }

    func load() async {
        switch pending.source {
        case .invalidLink(let message):
            phase = .failed(message)
            return
        case .link(let link):
            phase = .loading
            guard account.signedIn else {
                phase = .signedOut
                return
            }
            do {
                async let reqTask = backend.getRequest(gateway: link.gateway, requestID: link.requestID)
                async let agentsTask = backend.listAgents()
                let (req, listed) = try await (reqTask, agentsTask)
                guard account.signedIn else {
                    handleSignedOut()
                    return
                }
                machines = listed
                label = req.clientName.isEmpty ? "AI app" : req.clientName
                selected = []
                ended = false
                problem = nil
                phase = .ready(req)
            } catch {
                phase = .failed(McpConnectModel.describeError(error))
            }
        }
    }

    func deny() async {
        if ended {
            onClose()
            return
        }
        guard case .ready(let req) = phase else {
            onClose()
            return
        }
        busy = true
        problem = nil
        do {
            try await backend.deny(gateway: req.gateway, requestID: req.requestID)
            busy = false
            onClose()
        } catch {
            busy = false
            problem = McpConnectModel.describeError(error)
        }
    }

    func approve() async {
        guard case .ready(let req) = phase else { return }
        let selections = McpConnectModel.selectionPayload(machines: machines, selected: selected)
        guard !selections.isEmpty else { return }
        busy = true
        problem = nil
        do {
            let res = try await backend.approve(
                gateway: req.gateway,
                requestID: req.requestID,
                code: McpConnectModel.normalizeHumanCode(code),
                label: label.trimmingCharacters(in: .whitespacesAndNewlines),
                devicePub: req.devicePub,
                selections: selections
            )
            if res.approved {
                busy = false
                AppHaptics.notification(.success)
                onApproved()
                onClose()
                return
            }
            busy = false
            AppHaptics.notification(.error)
            if res.wrongCode {
                if res.denied || res.attemptsLeft <= 0 {
                    ended = true
                }
                let msg = McpConnectModel.wrongCodeMessage(attemptsLeft: res.attemptsLeft)
                if let extra = res.problem, !extra.isEmpty {
                    problem = "\(msg) (\(extra))"
                } else {
                    problem = msg
                }
                return
            }
            if res.notPending {
                ended = true
                problem = res.problem ?? "This connection request is no longer pending."
                return
            }
            problem = res.problem ?? "Couldn't approve this connection."
        } catch {
            busy = false
            AppHaptics.notification(.error)
            problem = McpConnectModel.describeError(error)
        }
    }
}

/// Native iPhone/iPad approval sheet for `herdrup://mcp-connect` deep links.
/// Keeps the entire form inside a ScrollView with LazyVStack and pins Deny/Approve in a
/// bottom bar so 100+ agents scroll smoothly even with the software keyboard open.
struct McpConnectSheet: View {
    @StateObject private var model: McpConnectSheetModel
    @ObservedObject private var account = HerdrUpAccount.shared
    @FocusState private var codeFocused: Bool
    @FocusState private var searchFocused: Bool
    @State private var showSignIn = false
    let onClose: () -> Void

    init(
        pending: PendingMcpConnect,
        backend: any McpConnectBackend,
        onBusyChange: @escaping (Bool) -> Void = { _ in },
        onApproved: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        _model = StateObject(wrappedValue: McpConnectSheetModel(
            pending: pending,
            backend: backend,
            onBusyChange: onBusyChange,
            onApproved: onApproved,
            onClose: onClose
        ))
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 0) {
            switch model.phase {
            case .loading:
                loadingBody
            case .signedOut:
                signedOutBody
            case .failed(let message):
                failedBody(message)
            case .ready(let req):
                readyBody(req)
            }
        }
        .background(Palette.surface.ignoresSafeArea())
        .interactiveDismissDisabled(model.busy)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mcp-connect-sheet")
        .task { await model.load() }
        .onChange(of: account.signedIn) { _, signedIn in
            if signedIn {
                if model.phase == .signedOut {
                    showSignIn = false
                    Task { await model.load() }
                }
            } else {
                model.handleSignedOut()
            }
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

    // MARK: - States

    private var loadingBody: some View {
        VStack(spacing: DesignTokens.Space.stackLarge) {
            Spacer()
            Spinner(diameter: 20, lineWidth: 2)
            Text("Connect AI app")
                .font(Typography.app(DesignTokens.Text.BarTitle.size, DesignTokens.Text.BarTitle.weight))
                .foregroundStyle(Palette.text)
            Text("Loading connection request…")
                .font(Typography.app(14))
                .foregroundStyle(Palette.textDim)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(DesignTokens.Space.rowLead)
    }

    private var signedOutBody: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DesignTokens.Space.stackLarge) {
                    Text("Sign in to connect an AI app")
                        .font(Typography.app(DesignTokens.Text.BarTitle.size, DesignTokens.Text.BarTitle.weight))
                        .foregroundStyle(Palette.text)
                        .multilineTextAlignment(.center)
                    Text("Sign in to your HerdrUp account first, then open the connection link again.")
                        .font(Typography.app(14))
                        .foregroundStyle(Palette.textDim)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, DesignTokens.Space.rowLead)
                .padding(.top, DesignTokens.Space.rowLead)
                .padding(.bottom, DesignTokens.Space.screenInset)
            }
            Divider().overlay(Palette.hairline)
            HStack(spacing: DesignTokens.Space.stackMedium) {
                Button("Cancel") { onClose() }
                    .buttonStyle(.capsule(.secondary, .large, fullWidth: true))
                    .accessibilityIdentifier("mcp-connect-cancel")
                Button("Sign in") { showSignIn = true }
                    .buttonStyle(.capsule(.filled, .large, fullWidth: true))
                    .accessibilityIdentifier("mcp-connect-signin")
            }
            .padding(.horizontal, DesignTokens.Space.rowLead)
            .padding(.vertical, DesignTokens.Space.screenInset)
        }
    }

    private func failedBody(_ message: String) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DesignTokens.Space.stackLarge) {
                    Text("Couldn't open connection request")
                        .font(Typography.app(DesignTokens.Text.BarTitle.size, DesignTokens.Text.BarTitle.weight))
                        .foregroundStyle(Palette.text)
                        .multilineTextAlignment(.center)
                    Text(message)
                        .font(Typography.app(14))
                        .foregroundStyle(Palette.textDim)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("mcp-connect-error")
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, DesignTokens.Space.rowLead)
                .padding(.top, DesignTokens.Space.rowLead)
                .padding(.bottom, DesignTokens.Space.screenInset)
            }
            Divider().overlay(Palette.hairline)
            HStack {
                Button("Close") { onClose() }
                    .buttonStyle(.capsule(.filled, .large, fullWidth: true))
                    .accessibilityIdentifier("mcp-connect-close")
            }
            .padding(.horizontal, DesignTokens.Space.rowLead)
            .padding(.vertical, DesignTokens.Space.screenInset)
        }
    }

    // MARK: - Ready form

    private func readyBody(_ req: McpConnectRequest) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
                    header(req)
                    codeSection
                    labelSection
                    agentsSection
                    scopeNote
                    if let problem = model.problem, !problem.isEmpty {
                        FieldErrorLine(problem)
                            .accessibilityIdentifier("mcp-connect-problem")
                    }
                }
                .padding(.horizontal, DesignTokens.Space.rowLead)
                .padding(.top, DesignTokens.Space.rowLead)
                .padding(.bottom, DesignTokens.Space.screenInset)
            }
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier("mcp-connect-scroll")

            Divider().overlay(Palette.hairline)
            actionBar
        }
    }

    private func header(_ req: McpConnectRequest) -> some View {
        let appName = req.clientName.isEmpty ? "AI app" : req.clientName
        let host = req.redirectHost.isEmpty ? "unknown host" : req.redirectHost
        return VStack(spacing: DesignTokens.Space.stackSmall) {
            Text("Connect \(appName)?")
                .font(Typography.app(DesignTokens.Text.BarTitle.size, DesignTokens.Text.BarTitle.weight))
                .foregroundStyle(Palette.text)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("mcp-connect-title")
            HStack(spacing: DesignTokens.Space.stackSmall) {
                Text("Redirects to")
                    .font(Typography.app(13))
                    .foregroundStyle(Palette.textDim)
                Text(host)
                    .font(Typography.machine(12, .medium))
                    .foregroundStyle(Palette.text)
                    .padding(.horizontal, DesignTokens.Space.stackMedium)
                    .padding(.vertical, DesignTokens.Space.stackTight)
                    .background(Palette.ground, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
                            .stroke(Palette.hairline, lineWidth: 1)
                    )
                    .accessibilityIdentifier("mcp-connect-host")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, DesignTokens.Space.stackSmall)
    }

    private var codeSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            Text("Code from the AI app's page")
                .font(Typography.app(13, .medium))
                .foregroundStyle(Palette.textDim)
            TextField("ABCD-2345", text: $model.code)
                .font(Typography.machine(17, .medium))
                .foregroundStyle(Palette.text)
                .multilineTextAlignment(.center)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .textContentType(.oneTimeCode)
                .focused($codeFocused)
                .disabled(model.busy || model.ended)
                .padding(.horizontal, DesignTokens.Space.stackLarge)
                .padding(.vertical, DesignTokens.Space.stackLarge)
                .background(Palette.ground, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
                        .stroke(codeFocused ? Palette.brand : Palette.hairline, lineWidth: 1)
                )
                .accessibilityIdentifier("mcp-connect-code")
        }
    }

    private var labelSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            Text("Connection name")
                .font(Typography.app(13, .medium))
                .foregroundStyle(Palette.textDim)
            TextField("Connection name", text: $model.label)
                .font(Typography.app(14))
                .foregroundStyle(Palette.text)
                .disabled(model.busy || model.ended)
                .padding(.horizontal, DesignTokens.Space.stackLarge)
                .padding(.vertical, DesignTokens.Space.stackLarge)
                .background(Palette.ground, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
                        .stroke(Palette.hairline, lineWidth: 1)
                )
                .accessibilityIdentifier("mcp-connect-label")
        }
    }

    private var agentsSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            HStack {
                Text("Agents")
                    .font(Typography.app(13, .medium))
                    .foregroundStyle(Palette.textDim)
                Spacer()
                if model.selected.count > 0 {
                    Text("\(model.selected.count) selected")
                        .font(Typography.machine(12))
                        .foregroundStyle(Palette.textFaint)
                }
            }

            if model.showsSearch {
                InlineSearchField(
                    placeholder: "Search agents or machines",
                    text: $model.searchQuery,
                    focus: $searchFocused,
                    identifierPrefix: "mcp-connect-search"
                )
            }

            if model.machines.isEmpty {
                neutralCard {
                    Text("No reachable machines support AI app connections yet. Update herdr on your machines.")
                        .font(Typography.app(13))
                        .foregroundStyle(Palette.textFaint)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(DesignTokens.Space.stackLarge)
                }
            } else if model.filteredMachines.isEmpty {
                neutralCard {
                    Text("No agents match \"\(model.searchQuery)\".")
                        .font(Typography.app(13))
                        .foregroundStyle(Palette.textFaint)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(DesignTokens.Space.stackLarge)
                }
            } else {
                ForEach(model.filteredMachines) { machine in
                    machineCard(machine)
                }
            }
        }
    }

    private func machineCard(_ machine: McpConnectMachineAgents) -> some View {
        neutralCard {
            VStack(spacing: 0) {
                HStack {
                    Text(machine.machineLabel)
                        .font(Typography.app(13, .medium))
                        .foregroundStyle(Palette.textDim)
                    Spacer()
                    if machine.unavailable == nil {
                        Text("\(machine.agents.count) \(machine.agents.count == 1 ? "agent" : "agents")")
                            .font(Typography.machine(12))
                            .foregroundStyle(Palette.textFaint)
                    }
                }
                .padding(.horizontal, DesignTokens.Space.stackLarge)
                .padding(.vertical, DesignTokens.Space.stackMedium)

                ForEach(machine.agents) { agent in
                    Divider().overlay(Palette.hairlineQuiet)
                    agentRow(machineID: machine.machineID, agent: agent)
                }
                McpMachineNote(unavailable: machine.unavailableNote, hasAgents: !machine.agents.isEmpty,
                               asleep: machine.asleepNote)
            }
        }
    }

    private func agentRow(machineID: String, agent: McpConnectAgent) -> some View {
        let checked = model.isSelected(machineID: machineID, terminalID: agent.terminalID)
        return Button {
            model.toggleAgent(machineID: machineID, terminalID: agent.terminalID)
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
        .disabled(model.busy || model.ended)
        .accessibilityIdentifier("mcp-agent-\(machineID)-\(agent.terminalID)")
        .accessibilityValue(checked ? "selected" : "unselected")
    }

    private var scopeNote: some View {
        Text("Selected agents can be read and sent messages.")
            .font(Typography.app(13))
            .foregroundStyle(Palette.textDim)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignTokens.Space.stackLarge)
            .padding(.vertical, DesignTokens.Space.stackMedium)
            .background(Palette.ground, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
                    .stroke(Palette.hairline, lineWidth: 1)
            )
    }

    private var actionBar: some View {
        HStack(spacing: DesignTokens.Space.stackMedium) {
            Button(model.ended ? "Close" : "Deny") {
                Task { await model.deny() }
            }
            .buttonStyle(.capsule(.secondary, .large, fullWidth: true))
            .disabled(model.busy)
            .accessibilityIdentifier("mcp-connect-deny")

            Button(model.busy ? "Approving…" : "Approve") {
                Task { await model.approve() }
            }
            .buttonStyle(.capsule(.filled, .large, fullWidth: true, busy: model.busy))
            .disabled(!model.canApprove)
            .accessibilityIdentifier("mcp-connect-approve")
        }
        .padding(.horizontal, DesignTokens.Space.rowLead)
        .padding(.vertical, DesignTokens.Space.screenInset)
    }

    private func neutralCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .background(Palette.ground, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .stroke(Palette.hairline, lineWidth: 1)
            )
    }
}

/// The line that ends a machine's card: why it cannot share, how many of its agents sleep, or
/// that it runs none.
struct McpMachineNote: View {
    let unavailable: String?
    let hasAgents: Bool
    let asleep: String?

    var body: some View {
        if let text = unavailable ?? asleep ?? (hasAgents ? nil : "No active agents on this machine.") {
            Divider().overlay(Palette.hairlineQuiet)
            Text(text)
                .font(Typography.app(13))
                .foregroundStyle(Palette.textFaint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DesignTokens.Space.stackLarge)
                .padding(.vertical, DesignTokens.Space.stackMedium)
        }
    }
}
