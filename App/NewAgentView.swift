import SwiftUI
import UIKit
import HerdrKit

/// New agent: the desktop's composer (herdrup-desktop create.ts showNewAgent). Where the agent
/// starts (the machine, then a folder chip) above one box holding the agent and account chips,
/// an optional name, the task, and Start agent at its foot. Start splits a pane and launches the
/// agent; the task is NOT sent here (see `start()`): it waits in the new agent's composer.
struct NewAgentView: View {
    let client: HerdrClient
    /// Called after the agent is spawned, with the new pane id, the agent's
    /// (normalized) name, and the trimmed task. The caller opens that pane with the
    /// task pre-filled — the task is NOT sent here (see `start()`).
    let onStarted: (_ paneID: String, _ name: String, _ task: String) -> Void
    let onCancel: () -> Void

    /// The connected machine's saved nickname, else its host (`hostLabel(for:)`): display only.
    @Environment(\.guestMachineLabel) private var machine
    /// The connection's stable identity (`SessionChoice.machineKey`): what remembered choices are
    /// kept under, since two machines may share a label and account IDs are local to a daemon.
    @Environment(\.connectionMachineKey) private var machineKey
    @State private var folder = ""
    @State private var kind = "claude"
    /// The credential account (`accounts.list` id) to start under; "" is the harness's own.
    @State private var account = ""
    @State private var name = ""
    @State private var task = ""
    @State private var starting = false
    @State private var errorMessage: String?
    /// Set once the user picks an agent or account, so the remembered ones loading late
    /// never overwrite that choice.
    @State private var kindPicked = false
    @State private var accountPicked = false
    @FocusState private var focusedField: NewAgentField?
    private enum NewAgentField: Hashable { case folder, name, task }
    /// The harnesses actually installed on the connected machine (`agent.kinds`), fetched on appear.
    /// Empty until loaded, or on a daemon too old to report them — then the static fallback is used.
    @State private var installedKinds: [String] = []
    /// The machine's credential accounts (`accounts.list`); empty until loaded, or on a daemon
    /// without accounts — then the account chip is hidden and the harness's own credentials start it.
    @State private var accounts: [CredentialAccount] = []
    /// Whether `agent.kinds` has answered (or failed): until then the agent chip offers the
    /// static fallback, and Start waits so it never launches a harness the machine lacks.
    @State private var kindsSettled = false
    @State private var accountLookup = AccountLookup.loading
    /// The folder chooser (a popover on iPad, a sheet on iPhone) and, over it, the remote
    /// folder browser (`fs.list_dir`).
    @State private var showFolderChooser = false
    @State private var showFolderBrowser = false

    /// Static fallback kinds for a daemon that can't report installed harnesses.
    private static let kinds = ["claude", "codex", "gemini"]
    /// The harness's own credentials, as the account chip and its list name them.
    private static let defaultAccount = "Default account"
    private static let folderError = "Absolute path, or leave blank for current folder."
    /// herdr's agent labels (src/detect/mod.rs Agent::ALL), named as their makers name them;
    /// the desktop composer's createModel.ts KIND_NAMES.
    private static let kindNames: [String: String] = [
        "pi": "Pi", "claude": "Claude Code", "codex": "Codex", "gemini": "Gemini CLI",
        "cursor": "Cursor", "devin": "Devin", "agy": "Antigravity", "cline": "Cline",
        "omp": "Oh My Pi", "mastracode": "Mastra Code", "opencode": "OpenCode",
        "copilot": "GitHub Copilot", "kimi": "Kimi", "kiro": "Kiro", "droid": "Droid", "amp": "Amp",
        "grok": "Grok", "hermes": "Hermes", "kilo": "Kilo Code", "qodercli": "Qoder",
        "qwen": "Qwen Code", "letta": "Letta Code", "maki": "Maki", "muse": "Muse",
    ]
    private static let lastKindKey = "newAgent.lastKind"

    init(client: HerdrClient,
         onStarted: @escaping (_ paneID: String, _ name: String, _ task: String) -> Void = { _, _, _ in },
         onCancel: @escaping () -> Void = {}) {
        self.client = client
        self.onStarted = onStarted
        self.onCancel = onCancel
    }

    /// The kinds the agent chip offers: the installed harnesses, or the static list on an older daemon.
    private var menuKinds: [String] { installedKinds.isEmpty ? Self.kinds : installedKinds }
    /// The accounts the chosen kind can start under (herdr refuses another kind's).
    private var kindAccounts: [CredentialAccount] { accounts.filter { $0.kind == kind } }
    private var trimmedFolder: String { folder.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// A folder must be ABSOLUTE (or blank = follow the focused pane). The phone
    /// cannot expand "~" or a relative path — the remote $HOME is unknown here —
    /// and the server would silently drop a non-directory and spawn in $HOME. So
    /// reject anything non-absolute at the form rather than run in the wrong place.
    private var folderValid: Bool { trimmedFolder.isEmpty || trimmedFolder.hasPrefix("/") }
    private var canStart: Bool {
        !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && folderValid && !starting
            && kindsSettled && menuKinds.contains(kind)
            && accountSettled
    }
    /// The account to start under is known: the lookup answered (or the daemon has no accounts),
    /// or the user chose one. A failed or pending lookup never starts on a guessed default.
    private var accountSettled: Bool {
        accountLookup == .loaded || accountLookup == .unsupported || accountPicked
    }
    /// The lookup failed and nothing was chosen instead: the chip and note ask for a choice.
    private var accountUnresolved: Bool { accountLookup == .failed && !accountPicked }
    /// The agent's name when none is typed — the folder's basename, else the kind. herdr
    /// validates the name; a duplicate surfaces as a start error rather than being guessed.
    private var derivedName: String {
        if !trimmedFolder.isEmpty {
            let base = URL(fileURLWithPath: trimmedFolder).lastPathComponent
            if !base.isEmpty && base != "/" { return base }
        }
        return kind
    }
    private var composerFocused: Bool { focusedField == .name || focusedField == .task }
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private static func kindName(_ kind: String) -> String { kindNames[kind] ?? kind }
    private static func accountKey(machine: String, kind: String) -> String {
        "newAgent.lastAccount.\(machine).\(kind)"
    }

    var body: some View {
        ZStack {
            Palette.ground.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        contextLine
                        composer
                        noteLine
                    }
                    .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 20)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        // Under a .sheet a swipe-down is an unguarded exit, but a spawn keeps running
        // off-screen and its queued pane would be stranded (pendingOpenSlot never
        // drains, then fires on an unrelated sheet close). Block interactive dismissal
        // mid-spawn — the same invariant the close button's .disabled(starting) holds.
        .interactiveDismissDisabled(starting)
        .task { await loadChoices() }
    }

    // MARK: Header and where it starts

    private var header: some View {
        HStack(spacing: 12) {
            Text("New agent")
                .font(Typography.app(20, .semibold))
                .foregroundStyle(Palette.text)
            Spacer(minLength: 8)
            Button { onCancel() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.textDim)
            }
            .buttonStyle(.circle())
            .accessibilityLabel("Close")
            .disabled(starting)   // no dismiss mid-spawn — the op would keep running off-screen
        }
        .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 2)
    }

    /// The machine, a slash, and the folder chip: where the new pane opens.
    private var contextLine: some View {
        HStack(spacing: 8) {
            if !machine.isEmpty {
                Image(systemName: "server.rack")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Palette.textDim)
                    .accessibilityHidden(true)
                Text(machine)
                    .font(Typography.machine(14))
                    .foregroundStyle(Palette.textDim)
                    .lineLimit(1)
                    .accessibilityLabel("Machine \(machine)")
                Text("/")
                    .font(Typography.machine(14))
                    .foregroundStyle(Palette.textFaint)
                    .accessibilityHidden(true)
            }
            folderChip
            Spacer(minLength: 0)
        }
    }

    private var folderChip: some View {
        Button { showFolderChooser = true } label: {
            chipLabel(trimmedFolder.isEmpty ? "Current folder" : trimmedFolder,
                      mono: !trimmedFolder.isEmpty, dim: trimmedFolder.isEmpty) {
                chipIcon("folder")
            }
        }
        .buttonStyle(.plain)
        .disabled(starting)
        .accessibilityLabel("Folder: \(trimmedFolder.isEmpty ? "current folder" : trimmedFolder)")
        .popover(isPresented: $showFolderChooser, arrowEdge: .top) {
            folderChooser
                // iPad: a popover about 380 wide (desktop's folder list); iPhone: a sheet.
                .frame(idealWidth: 380)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.medium])
                .presentationBackground(Palette.ground)
        }
    }

    /// Type an absolute path, browse the machine's folders, or go back to the current folder.
    private var folderChooser: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Folder")
                .font(Typography.app(15, .semibold))
                .foregroundStyle(Palette.text)
            TextField("/root/project", text: $folder)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(Typography.machine(15))
                .focused($focusedField, equals: .folder)
                .submitLabel(.done)
                .onSubmit { if folderValid { showFolderChooser = false } }
                .herdrField(invalid: !folderValid, focused: focusedField == .folder)
            if !folderValid { FieldErrorLine(Self.folderError) }
            folderChooserActions
            Spacer(minLength: 0)
        }
        .padding(20)
        // The remote folder browser (fs.list_dir), over the chooser. On pick, fill the path.
        .sheet(isPresented: $showFolderBrowser) {
            FolderBrowser(client: client, initialPath: trimmedFolder.isEmpty ? nil : trimmedFolder) { picked in
                folder = picked
            }
        }
    }

    private var folderChooserActions: some View {
        HStack(spacing: 8) {
            Button { showFolderBrowser = true } label: {
                Label("Browse folders…", systemImage: "folder")
            }
            .buttonStyle(.capsule(.secondary))
            Button("Current folder") {
                folder = ""
                showFolderChooser = false
            }
            .buttonStyle(.capsule(.plain))
            .disabled(trimmedFolder.isEmpty)
            Spacer(minLength: 0)
            Button("Done") { showFolderChooser = false }
                .buttonStyle(.capsule(.filled))
                .disabled(!folderValid)
        }
    }

    // MARK: The composer

    private var composer: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                agentChip
                accountChip
                Spacer(minLength: 0)
            }
            nameField
            taskEditor
            composerFoot
        }
        .padding(12)
        .background(Palette.surface, in: shape)
        .overlay(shape.stroke(composerFocused ? Palette.brand : Palette.hairline, lineWidth: 1))
    }

    private var agentChip: some View {
        Menu {
            ForEach(menuKinds, id: \.self) { value in
                Button { pick(kind: value) } label: {
                    menuItem(Self.kindName(value), picked: value == kind)
                }
            }
        } label: {
            chipLabel(Self.kindName(kind), mono: false) { kindTile(kind) }
        }
        .disabled(starting)
        .accessibilityLabel("Agent: \(Self.kindName(kind))")
    }

    @ViewBuilder
    private var accountChip: some View {
        if !kindAccounts.isEmpty || accountLookup == .failed {
            Menu {
                Button { pick(account: "") } label: {
                    menuItem(Self.defaultAccount, picked: account.isEmpty && !accountUnresolved)
                }
                ForEach(kindAccounts) { item in
                    Button { pick(account: item.id) } label: {
                        menuItem(accountLabel(item.id), picked: account == item.id)
                    }
                }
                if accountLookup == .failed {
                    Button { Task { await loadAccounts() } } label: {
                        Label("Load accounts again", systemImage: "arrow.clockwise")
                    }
                }
            } label: {
                chipLabel(accountUnresolved ? "Choose account" : accountLabel(account),
                          mono: !account.isEmpty && !accountUnresolved) { chipIcon("person") }
            }
            .disabled(starting)
            .accessibilityLabel(accountUnresolved ? "Account: not loaded" : "Account: \(accountLabel(account))")
        }
    }

    /// Optional: the agent's name and its pane's label; empty names it after the folder.
    private var nameField: some View {
        TextField("", text: $name, prompt: Text("Name (optional)").foregroundStyle(Palette.textFaint))
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .font(Typography.app(15))
            .foregroundStyle(Palette.text)
            .focused($focusedField, equals: .name)
            .submitLabel(.next)
            .onSubmit { focusedField = .task }
            .padding(.horizontal, 5).padding(.top, 6)
            .accessibilityLabel("Agent name")
    }

    private var taskEditor: some View {
        TextEditor(text: $task)
            .font(Typography.app(15))
            .foregroundStyle(Palette.text)
            .scrollContentBackground(.hidden)
            .frame(minHeight: 120)
            .focused($focusedField, equals: .task)
            .accessibilityLabel("Task")
            .overlay(alignment: .topLeading) {
                if task.isEmpty {
                    Text("What should the agent do?")
                        .font(Typography.app(15))
                        .foregroundStyle(Palette.textFaint)
                        .padding(.horizontal, 5).padding(.top, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }

    private var composerFoot: some View {
        HStack(spacing: 8) {
            // A hardware keyboard's shortcut, where one is usual.
            if isPad {
                Text("⌘↵ to start")
                    .font(Typography.machine(12))
                    .foregroundStyle(Palette.textFaint)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 0)
            Button("Start agent") { start() }
                .buttonStyle(.capsule(.filled, .regular, busy: starting))
                .disabled(!canStart)
                .keyboardShortcut(.return, modifiers: .command)
        }
    }

    /// Under the box: what went wrong, else what Start does with the task.
    @ViewBuilder
    private var noteLine: some View {
        if let errorMessage {
            FieldErrorLine(errorMessage)
        } else if !folderValid {
            FieldErrorLine(Self.folderError)
        } else if accountUnresolved {
            FieldErrorLine("This machine's accounts didn't load. Load them again, or choose the default account.")
        } else {
            Text("Opens in the chat. You send it.")
                .font(Typography.app(13))
                .foregroundStyle(Palette.textDim)
        }
    }

    // MARK: Chips

    private func chipLabel<Leading: View>(_ text: String, mono: Bool, dim: Bool = false,
                                          @ViewBuilder leading: () -> Leading) -> some View {
        HStack(spacing: 6) {
            leading()
            Text(text)
                .font(mono ? Typography.machine(14) : Typography.app(14, .medium))
                .foregroundStyle(dim ? Palette.textDim : Palette.text)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Palette.textFaint)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: DesignTokens.Size.control)
        .background(Palette.surfaceRaised, in: Capsule())
        .overlay(Capsule().stroke(Palette.hairline, lineWidth: 1))
        .contentShape(Capsule())
    }

    private func chipIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Palette.textDim)
            .accessibilityHidden(true)
    }

    /// The agent's identity tile, as its cards and account rows draw it (`AgentIdentity`).
    private func kindTile(_ value: String) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.badgeSquare, style: .continuous)
                .fill(AgentIdentity.gradient(for: value))
            Text(AgentIdentity.glyph(for: value))
                .font(Typography.app(12, .bold))
                .foregroundStyle(.white)
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func menuItem(_ title: String, picked: Bool) -> some View {
        if picked {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }

    /// The account's own label, with its ID when another of the kind's accounts or the default
    /// account shares that label (so an account labelled "Default account" isn't taken for the
    /// harness's credentials).
    private func accountLabel(_ id: String) -> String {
        guard !id.isEmpty, let item = kindAccounts.first(where: { $0.id == id }) else {
            return Self.defaultAccount
        }
        let collides = item.label == Self.defaultAccount
            || kindAccounts.contains { $0.id != item.id && $0.label == item.label }
        return collides ? "\(item.label) (\(item.id))" : item.label
    }

    // MARK: Choices

    private func pick(kind value: String) {
        kindPicked = true
        guard value != kind else { return }
        kind = value
        account = rememberedAccount(for: value)
    }

    private func pick(account value: String) {
        accountPicked = true
        account = value
    }

    /// The account `kind` last started under on this machine, if it still exists; else "".
    private func rememberedAccount(for kind: String) -> String {
        guard let last = UserDefaults.standard.string(forKey: Self.accountKey(machine: machineKey, kind: kind)),
              accounts.contains(where: { $0.kind == kind && $0.id == last }) else { return "" }
        return last
    }

    /// The installed harnesses (`try?` degrades to the static list on a daemon without
    /// agent.kinds), then the accounts; then the last started kind and its account on this
    /// machine, unless the user picked already. A kind picked from the fallback list that the
    /// machine does not offer is dropped, with any account picked for it.
    private func loadChoices() async {
        let kinds = (try? await client.agentKinds())?.filter { $0.installed }.map(\.kind) ?? []
        if !kinds.isEmpty { installedKinds = kinds }
        if kindPicked && !menuKinds.contains(kind) {
            kindPicked = false
            accountPicked = false
            account = ""
        }
        if !kindPicked {
            if let last = UserDefaults.standard.string(forKey: Self.lastKindKey), menuKinds.contains(last) {
                kind = last
            } else if !menuKinds.contains(kind) {
                kind = menuKinds.first ?? kind
            }
        }
        kindsSettled = true
        await loadAccounts()
    }

    /// `accounts.list`: a daemon without it has no accounts; a failed lookup keeps the
    /// accounts already known and leaves the choice to the user.
    private func loadAccounts() async {
        accountLookup = .loading
        do {
            accounts = try await client.accountsList()
            accountLookup = .loaded
        } catch let error as APIError where HerdrClient.isUnknownMethod(error, "accounts.list") {
            accounts = []
            accountLookup = .unsupported
        } catch {
            accountLookup = .failed
        }
        if !accountPicked && accountLookup == .loaded { account = rememberedAccount(for: kind) }
    }

    /// The kind always; the account only from a lookup that answered, so a failure (or a daemon
    /// without accounts) never overwrites the account remembered for this machine.
    private func rememberStart(kind: String, account: String) {
        let defaults = UserDefaults.standard
        defaults.set(kind, forKey: Self.lastKindKey)
        if accountLookup == .loaded {
            defaults.set(account, forKey: Self.accountKey(machine: machineKey, kind: kind))
        }
    }

    // MARK: Start

    /// The spawn: split a pane in the folder, then start the agent once the new
    /// pane's shell can take it (`startAgentWhenShellReady`, herdrup#435). It does NOT
    /// send the task here. `agent.start` only initiates launch; `agent.prompt`
    /// refuses (agent_not_ready) for a variable, sometimes-long window until the
    /// agent registers as a promptable known agent with a composer, and there is no
    /// reliable client-pollable readiness flag to wait on (interactive_ready is not
    /// populated on this path). So rather than auto-deliver into a not-ready agent
    /// (or spin on a poll that never flips), we hand the pane + task back to the
    /// caller, which opens the agent's terminal with the task PRE-FILLED. The
    /// terminal's input router sends it as a proper prompt the moment the pane
    /// reports a composer (InputMode.intent) — one deliberate tap, no lost task.
    ///
    /// Failure is surfaced honestly by WHERE it failed:
    ///   - before the agent starts (split failed) → nothing to clean up.
    ///   - after the split but the start failed → the pane is an orphan with no
    ///     live agent, so close it (safe) and a retry starts clean.
    private func start() {
        guard canStart else { return }   // re-entry invariant, not just Button.disabled
        starting = true
        errorMessage = nil
        let cwd = trimmedFolder
        let taskText = task.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // To the server grammar BEFORE splitting.
        let agentName = AgentName.normalize(typedName.isEmpty ? derivedName : typedName)
        let chosenKind = kind
        let chosenAccount = account
        Task {
            defer { starting = false }
            var createdPane: String?
            do {
                let paneID = try await client.splitPane(cwd: cwd.isEmpty ? nil : cwd)
                createdPane = paneID
                _ = try await client.startAgentWhenShellReady(
                    name: agentName, kind: chosenKind, paneID: paneID,
                    account: chosenAccount.isEmpty ? nil : chosenAccount)
                rememberStart(kind: chosenKind, account: chosenAccount)
                onStarted(paneID, agentName, taskText)
            } catch let startError {
                if let pane = createdPane {
                    // startAgent failed after the split left an orphan pane; close
                    // it so a retry does not accumulate empty panes. Disclose if the
                    // cleanup ALSO failed — otherwise an invisible agent-less pane
                    // lingers server-side and the next retry looks clean when it is
                    // not.
                    do {
                        try await client.closePane(paneID: pane)
                        errorMessage = "couldn't start the agent: \(startError)"
                    } catch {
                        errorMessage = "couldn't start the agent (\(startError)); also failed to "
                            + "clean up the empty pane (\(error)). It may need closing manually"
                    }
                } else {
                    errorMessage = "couldn't create the pane: \(startError)"
                }
            }
        }
    }
}

/// What the New agent sheet knows of the machine's credential accounts (`accounts.list`).
private enum AccountLookup {
    case loading, loaded, unsupported, failed
}

/// The connection's stable identity (`SessionChoice.machineKey`, `user@host:port`), injected by
/// the root view beside `guestMachineLabel`; empty outside a live connection.
private struct ConnectionMachineKey: EnvironmentKey {
    static let defaultValue = ""
}

/// Whether the connection shows a named herdr session instead of the machine's usual one.
private struct ConnectionNamedSessionKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var connectionMachineKey: String {
        get { self[ConnectionMachineKey.self] }
        set { self[ConnectionMachineKey.self] = newValue }
    }

    var connectionNamedSession: Bool {
        get { self[ConnectionNamedSessionKey.self] }
        set { self[ConnectionNamedSessionKey.self] = newValue }
    }
}
