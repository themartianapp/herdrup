import HerdrKit
import SafariServices
import SwiftUI

/// Signing omp in from its chat, and the messages that wait for it. Lives on `ChatModel`, so
/// both survive leaving the page; the messages themselves also survive closing the app.
@MainActor @Observable
final class ChatSignInModel {
    /// The page that is open over the chat.
    struct Page: Identifiable {
        let id = UUID()
        let url: URL
    }

    /// What the card does by itself while it is on screen.
    enum Stage: Hashable { case still, running, signedIn }

    // MARK: The sign-in

    private(set) var flow = AgentSignInFlow()
    private(set) var choices: AgentSignInChoices?
    private(set) var listFailed = false
    /// The rest of the services, with a search.
    var showsOthers = false
    /// Put away by the user: one line that opens the card again.
    var isFolded = false
    private(set) var page: Page?
    /// omp asked for a sign-in since this chat was opened.
    private(set) var wasNeeded = false

    private var submitting: Int?
    @ObservationIgnored private var submits = 0
    @ObservationIgnored private var isOpening = false
    @ObservationIgnored private var listener: SignInLoopbackListener?
    @ObservationIgnored private var client: HerdrClient?
    @ObservationIgnored private var target = ""

    var isSubmitting: Bool { submitting == flow.attempt }

    var stage: Stage {
        switch flow.phase {
        case .running: .running
        case .signedIn: .signedIn
        case .choosing, .starting, .failed: .still
        }
    }

    var step: AgentSignInStep? {
        flow.provider.flatMap { flow.step(named: name(of: $0)) }
    }

    var serviceName: String { name(of: flow.provider ?? "") }

    private func name(of provider: String) -> String {
        (choices ?? AgentSignInChoices([])).name(of: provider)
    }

    /// The card is on screen: what omp offers, and a sign-in that already runs.
    func appear(client: HerdrClient, target: String) async {
        self.client = client
        self.target = target
        async let list: Void = loadChoices()
        await poll()
        await list
    }

    func loadChoices() async {
        guard let client else { return }
        listFailed = false
        do {
            let fresh = AgentSignInChoices(try await client.agentSignInOptions(target: target).providers)
            if fresh.isEmpty { listFailed = choices == nil } else { choices = fresh }
        } catch {
            if !Task.isCancelled { listFailed = choices == nil }
        }
    }

    /// Runs as long as the card is on screen and `stage` stays the same. `refresh` reads the
    /// agent again: after the sign-in it is the agent that tells when omp can answer.
    func follow(refresh: () async -> Void) async {
        switch stage {
        case .still: return
        case .running:
            while stage == .running {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await poll()
            }
        case .signedIn:
            let attempt = flow.attempt
            for _ in 0..<30 {
                await refresh()
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, stage == .signedIn else { return }
            }
            flow.notTaken(attempt: attempt)
        }
    }

    private func poll() async {
        guard let client, !isSubmitting else { return }
        let attempt = flow.attempt, submits = submits
        do {
            let signIn = try await client.agentSignInStatus(target: target)
            // An answer sent meanwhile knows better.
            guard submits == self.submits else { return }
            take(signIn, attempt: attempt)
        } catch {
            guard submits == self.submits, !Task.isCancelled else { return }
            flow.statusFailed(error, attempt: attempt)
            closePageIfEnded()
        }
    }

    private func take(_ signIn: AgentSignIn?, attempt: Int) {
        flow.received(signIn, attempt: attempt)
        closePageIfEnded()
        // GitHub's company address: empty for everyone else, so nobody is asked.
        if flow.takeEmptyAnswer() { submit("") }
    }

    func start(_ provider: String) {
        guard let client else { return }
        let target = target
        let attempt = flow.start(provider)
        Task {
            do {
                let signIn = try await client.agentSignInStart(target: target, provider: provider)
                if attempt == flow.attempt {
                    take(signIn, attempt: attempt)
                } else if let signIn {
                    // Given up before the machine had it ready.
                    try? await client.agentSignInCancel(target: target, signInID: signIn.id)
                }
            } catch {
                flow.startFailed(error, attempt: attempt)
            }
        }
    }

    func submit(_ value: String) {
        guard let client, let running = flow.running, !isSubmitting else { return }
        let target = target, attempt = flow.attempt
        submits += 1
        submitting = attempt
        flow.answering()
        Task {
            do {
                let signIn = try await client.agentSignInSubmit(target: target, signInID: running.id, value: value)
                if submitting == attempt { submitting = nil }
                take(signIn, attempt: attempt)
            } catch {
                if submitting == attempt { submitting = nil }
                flow.submitFailed(error, attempt: attempt)
                closePageIfEnded()
            }
        }
    }

    func chooseAnother() {
        stop()
        showsOthers = false
    }

    func putAway() {
        chooseAnother()
        isFolded = true
    }

    private func stop() {
        let gone = flow.stop()
        closePage()
        guard let gone, let client else { return }
        let target = target
        Task { try? await client.agentSignInCancel(target: target, signInID: gone.id) }
    }

    /// omp has its login, from here or from elsewhere. Gives the service's name when it was
    /// this sign-in.
    func finish() async -> String? {
        if flow.running != nil { await poll() }
        let provider = flow.finish()
        closePage()
        showsOthers = false
        isFolded = false
        return provider.map { name(of: $0) }
    }

    // MARK: The page

    func openPage() {
        guard let running = flow.running, let url = step?.page, page == nil, !isOpening else { return }
        if let code = running.userCode { UIPasteboard.general.string = code }
        guard let callback = running.callback else { return show(url) }
        isOpening = true
        listener?.stop()
        let listener = SignInLoopbackListener(callback: callback, page: url) { [weak self] address in
            Task { @MainActor in self?.returned(address, to: running.id) }
        }
        self.listener = listener
        Task {
            await listener.start()
            isOpening = false
            guard self.listener === listener, flow.running?.id == running.id else { return listener.stop() }
            show(url)
        }
    }

    private func show(_ url: URL) {
        // On a Mac the page opens in the browser; the card stays and waits for the return.
        if ProcessInfo.processInfo.isiOSAppOnMac {
            UIApplication.shared.open(url)
        } else {
            page = Page(url: url)
        }
    }

    private func returned(_ address: String, to id: String) {
        guard flow.running?.id == id else { return }
        closePage()
        submit(address)
    }

    func closePage() {
        page = nil
        listener?.stop()
        listener = nil
    }

    private func closePageIfEnded() {
        if flow.running == nil { closePage() }
    }

    // MARK: The messages that wait

    /// Why they wait, as the agent tells it; nil when it can answer.
    private(set) var setup: AgentSetupRequired?
    private(set) var messages: [WaitingMessage] = []
    /// Being sent right now, with the bubble the chat shows for each.
    private var leaving: [String: String?] = [:]
    /// Sent without a bubble in the chat: shown until the chat has something of its own.
    private(set) var lastSent: WaitingMessage?
    @ObservationIgnored private var store: WaitingMessages?

    /// Seconds before the next try to send: none, then longer after each that did not go out.
    @ObservationIgnored private(set) var retryPause = 0.0

    func noteSetup(_ setup: AgentSetupRequired?) {
        self.setup = setup
        if setup != nil { wasNeeded = true }
    }

    func slowDown() { retryPause = min(60, max(1, retryPause * 2)) }

    func open(_ store: WaitingMessages) {
        self.store = store
        messages = store.all
    }

    /// The messages without a bubble of their own in the chat.
    var shown: [WaitingMessage] {
        messages.filter { message in
            guard let bubble = leaving[message.id] else { return true }
            return bubble == nil
        }
    }

    var hasBubbles: Bool { lastSent != nil || !shown.isEmpty }

    /// The next one goes out by itself once omp can answer.
    var nextID: String? { messages.first { !$0.isSending }?.id }

    func isLeaving(_ message: WaitingMessage) -> Bool { leaving[message.id] != nil }

    func caption(for message: WaitingMessage) -> String {
        if isLeaving(message) { return "Sending…" }
        if message.isSending { return "This may have been sent already" }
        guard let setup else { return "Not sent yet" }
        return setup.needsSignIn ? "Waits for the sign-in" : "Waits until omp is ready"
    }

    func hold(_ message: WaitingMessage) {
        store?.add(message)
        reload()
    }

    /// Marks a message as going out, on the device too: after a crash it is not sent again by
    /// itself. `id` is the one the user chose; without it the oldest goes.
    func claim(_ id: String? = nil) -> WaitingMessage? {
        let message: WaitingMessage?
        if let id { message = store?.claim(id) } else { message = store?.claimNext() }
        if let message { leaving[message.id] = .some(nil) }
        reload()
        return message
    }

    func drew(_ message: WaitingMessage, as bubble: String?) {
        leaving[message.id] = .some(bubble)
    }

    func sent(_ message: WaitingMessage) {
        if leaving[message.id] == .some(nil) { lastSent = message }
        retryPause = 0
        drop(message.id)
    }

    func forgetSent() { lastSent = nil }

    /// The machine refused it, so omp does not have it: it waits again.
    func refused(_ message: WaitingMessage) {
        slowDown()
        store?.release(message.id)
        leaving[message.id] = nil
        reload()
    }

    /// No answer came. A bubble in the chat goes on looking for it; without one the user decides.
    func unconfirmed(_ message: WaitingMessage) {
        if leaving[message.id] == .some(nil) { leaving[message.id] = nil }
    }

    /// The chat found these in the conversation.
    func settle(_ matched: Set<String>) {
        for (id, bubble) in leaving {
            if let bubble, matched.contains(bubble) { drop(id) }
        }
    }

    func takeBack(_ id: String) -> WaitingMessage? {
        guard leaving[id] == nil else { return nil }
        let message = store?.remove(id)
        reload()
        return message
    }

    private func drop(_ id: String) {
        _ = store?.remove(id)
        leaving[id] = nil
        reload()
    }

    private func reload() { messages = store?.all ?? [] }
}

/// What the sign-in asks the chat's page to do.
enum ChatSignInAction {
    case changeModel
    case send(String)
    case takeBack(String)
}

/// What the chat's page does for the sign-in while it exists, on screen or not: keeps `model`
/// current and lets the waiting messages out.
struct ChatSignInPageTasks: ViewModifier {
    let model: ChatSignInModel
    let client: HerdrClient
    /// The agent's terminal: its messages are kept under it.
    let agentKey: String
    /// Why the agent cannot answer; nil when it can.
    let setup: AgentSetupRequired?
    /// The agent takes messages.
    let canSend: Bool
    let matched: Set<String>
    /// Whether the machine can sign omp in; nil until it said so.
    @Binding var capable: Bool?
    /// The agent can answer again.
    let onReady: () -> Void
    let release: () async -> Void

    private struct Next: Hashable {
        let canSend: Bool
        let id: String?
    }

    private var machine: String {
        if case .machine(let key)? = client.contentCache?.owner { return key }
        return "local"
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: agentKey, initial: true) { _, key in
                model.open(WaitingMessages(machine: machine, agent: key))
            }
            .onChange(of: setup, initial: true) { _, setup in
                let waited = model.setup != nil
                model.noteSetup(setup)
                if waited, setup == nil { onReady() }
            }
            .onChange(of: matched) { _, matched in model.settle(matched) }
            .task(id: setup != nil) {
                guard setup != nil else { return }
                await askMachine()
            }
            .task(id: Next(canSend: canSend, id: model.nextID)) {
                guard canSend, model.nextID != nil else { return }
                await release()
            }
    }

    private func askMachine() async {
        while !Task.isCancelled {
            do {
                capable = try await client.knownCapabilities()?.agentSignin ?? false
                return
            } catch {
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

// MARK: - The card

/// The card over the message box while omp has no login.
struct ChatSetupCard: View {
    let card: AgentSetupCard
    let needsSignIn: Bool
    let model: ChatSignInModel
    let client: HerdrClient
    let target: String
    /// The room between the page's top and the message box.
    let maxHeight: CGFloat
    /// Reads the agent again.
    let refresh: () async -> Void
    let onOpenTerminal: () -> Void

    var body: some View {
        switch card {
        case .signIn:
            ChatSignInCard(model: model, maxHeight: maxHeight, onOpenTerminal: onOpenTerminal)
                .task { await model.appear(client: client, target: target) }
                .task(id: model.stage) { await model.follow(refresh: refresh) }
                .onDisappear { model.closePage() }
        case .terminal:
            terminal
        }
    }

    private var terminal: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
            ChatSignInHeader(title: needsSignIn ? "omp needs a sign-in" : "omp is not set up yet",
                             note: "Finish this in the terminal. Then omp answers here.")
            Button("Open Terminal", action: onOpenTerminal)
                .buttonStyle(.capsule(.filled, .large, fullWidth: true))
                .accessibilityIdentifier("signin-terminal")
        }
        .padding(DesignTokens.Space.rowTrail)
        .modifier(ChatSignInSurface())
    }
}

private struct ChatSignInCard: View {
    let model: ChatSignInModel
    let maxHeight: CGFloat
    let onOpenTerminal: () -> Void

    @State private var contentHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The rest of the list keeps its height while the search narrows it.
    private static let listHeight: CGFloat = 380
    private static let minHeight: CGFloat = 96

    private var room: CGFloat { max(Self.minHeight, maxHeight) }

    private var openPage: Binding<ChatSignInModel.Page?> {
        Binding(get: { model.page }, set: { if $0 == nil { model.closePage() } })
    }

    var body: some View {
        content
            .modifier(ChatSignInSurface())
            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: model.flow)
            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: model.showsOthers)
            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: model.isFolded)
            .sheet(item: openPage) { page in
                ChatSignInPage(url: page.url) { model.closePage() }
                    .ignoresSafeArea()
            }
    }

    @ViewBuilder
    private var content: some View {
        if model.isFolded {
            folded
        } else if model.showsOthers, model.flow.phase == .choosing, let choices = model.choices {
            ChatSignInOthers(choices: choices, model: model)
                .frame(height: min(room, Self.listHeight))
        } else {
            scrolling
        }
    }

    /// As tall as what it shows; scrolls once that is more than the page has room for, as in
    /// landscape or with the keyboard open.
    private var scrolling: some View {
        ScrollViewReader { proxy in
            ScrollView {
                screen(proxy)
                    .padding(DesignTokens.Space.rowTrail)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(room, max(contentHeight, Self.minHeight)))
        }
    }

    @ViewBuilder
    private func screen(_ proxy: ScrollViewProxy) -> some View {
        switch model.flow.phase {
        case .choosing:
            ChatSignInChoiceList(model: model, onOpenTerminal: onOpenTerminal)
        case .starting:
            ChatSignInWait(title: "Sign in to \(model.serviceName)", line: "One moment…", model: model, canLeave: true)
        case .running(let signIn):
            if let step = model.step {
                ChatSignInStepView(step: step, model: model) { withAnimation { proxy.scrollTo("field", anchor: .bottom) } }
                    .id(signIn.id)
            }
        case .signedIn:
            ChatSignInWait(title: "Signed in to \(model.serviceName)", line: "omp is getting ready…", model: model,
                           canLeave: false)
        case .failed(let problem, let provider):
            ChatSignInFailed(problem: problem, provider: provider, model: model, onOpenTerminal: onOpenTerminal)
        }
    }

    private var folded: some View {
        HStack(spacing: DesignTokens.Space.stackLarge) {
            Text("omp needs a sign-in to answer")
                .font(Typography.app(14))
                .foregroundStyle(Palette.textDim)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Sign in") { model.isFolded = false }
                .buttonStyle(.capsule(.filled))
                .accessibilityIdentifier("signin-unfold")
        }
        .padding(.leading, DesignTokens.Space.rowTrail)
        .padding(.trailing, DesignTokens.Space.stackMedium)
        .padding(.vertical, DesignTokens.Space.stackMedium)
    }
}

private struct ChatSignInSurface: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.group, style: .continuous)
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: shape)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline).allowsHitTesting(false)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat-signin")
    }
}

private struct ChatSignInHeader: View {
    let title: String
    var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
            Text(title)
                .font(Typography.app(17, .semibold))
                .foregroundStyle(Palette.text)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("signin-title")
            if let note {
                Text(note)
                    .font(Typography.app(14))
                    .foregroundStyle(Palette.textDim)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// What went wrong, in words; also read out.
private struct ChatSignInProblemText: View {
    let problem: AgentSignInProblem

    var body: some View {
        Text(problem.text)
            .font(Typography.app(14))
            .foregroundStyle(Palette.text)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("signin-problem")
            .onChange(of: problem, initial: true) { _, problem in
                UIAccessibility.post(notification: .announcement, argument: problem.text)
            }
    }
}

/// "Choose another AI" and "Cancel", under every step.
private struct ChatSignInLeave: View {
    let model: ChatSignInModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignTokens.Space.stackMedium) { buttons }
            VStack(spacing: DesignTokens.Space.stackSmall) { buttons }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var buttons: some View {
        Button("Choose another AI") { model.chooseAnother() }
            .buttonStyle(.capsule(.plain))
            .accessibilityIdentifier("signin-another")
        Button("Cancel") { model.putAway() }
            .buttonStyle(.capsule(.plain))
            .accessibilityIdentifier("signin-cancel")
    }
}

private struct ChatSignInWait: View {
    let title: String
    let line: String
    let model: ChatSignInModel
    let canLeave: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
            ChatSignInHeader(title: title)
            Spinner(label: line)
            if canLeave { ChatSignInLeave(model: model) }
        }
    }
}

private struct ChatSignInFailed: View {
    let problem: AgentSignInProblem
    let provider: String
    let model: ChatSignInModel
    let onOpenTerminal: () -> Void

    private var endsInTerminal: Bool { problem == .unavailable || problem == .notTaken }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
            ChatSignInHeader(title: "Sign in to \(model.serviceName)")
            ChatSignInProblemText(problem: problem)
            Button("Try again") { model.start(provider) }
                .buttonStyle(.capsule(.filled, .large, fullWidth: true))
                .accessibilityIdentifier("signin-retry")
            if let other = model.choices?.otherWay(for: provider) {
                Button("Sign in another way") { model.start(other) }
                    .buttonStyle(.capsule(.secondary, .large, fullWidth: true))
                    .accessibilityIdentifier("signin-other-way")
            }
            if endsInTerminal {
                Button("Open Terminal", action: onOpenTerminal)
                    .buttonStyle(.capsule(.secondary, .large, fullWidth: true))
                    .accessibilityIdentifier("signin-terminal")
            }
            ChatSignInLeave(model: model)
        }
    }
}

// MARK: - Which AI

private struct ChatSignInChoiceList: View {
    let model: ChatSignInModel
    let onOpenTerminal: () -> Void

    @State private var width: CGFloat = 0

    private var columns: [GridItem] {
        let scaled = width / max(Typography.scale, 1)
        let count = scaled >= 600 ? 4 : scaled >= 270 || width == 0 ? 2 : 1
        return Array(repeating: GridItem(.flexible(), spacing: DesignTokens.Space.stackMedium), count: count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
            ChatSignInHeader(title: "Which AI should answer?", note: "omp works with the plan you already have.")
            choices
            Button("Not now") { model.putAway() }
                .buttonStyle(.capsule(.plain))
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("signin-fold")
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    @ViewBuilder
    private var choices: some View {
        if let choices = model.choices {
            LazyVGrid(columns: columns, spacing: DesignTokens.Space.stackMedium) {
                ForEach(choices.tiles) { tile in
                    Button { model.start(tile.id) } label: {
                        ChatSignInTile(title: tile.title, detail: tile.detail) { ChatSignInMark(mark: tile.mark, name: tile.title) }
                    }
                    .buttonStyle(ChatSignInPressStyle())
                    .accessibilityIdentifier("signin-choice-\(tile.id)")
                }
                if !choices.others.isEmpty {
                    Button { model.showsOthers = true } label: {
                        ChatSignInTile(title: "A key", detail: choices.othersDetail) { ChatSignInKeyMark() }
                    }
                    .buttonStyle(ChatSignInPressStyle())
                    .accessibilityIdentifier("signin-more")
                }
            }
        } else if model.listFailed {
            ChatSignInProblemText(problem: .noList)
            Button("Try again") { Task { await model.loadChoices() } }
                .buttonStyle(.capsule(.filled, .large, fullWidth: true))
                .accessibilityIdentifier("signin-retry")
            Button("Open Terminal", action: onOpenTerminal)
                .buttonStyle(.capsule(.secondary, .large, fullWidth: true))
                .accessibilityIdentifier("signin-terminal")
        } else {
            Spinner(label: "One moment…")
        }
    }
}

private struct ChatSignInTile<Mark: View>: View {
    let title: String
    let detail: String?
    @ViewBuilder let mark: () -> Mark

    var body: some View {
        HStack(spacing: DesignTokens.Space.stackLarge) {
            mark()
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text(title).font(Typography.app(15, .semibold)).foregroundStyle(Palette.text)
                if let detail {
                    Text(detail).font(Typography.app(13)).foregroundStyle(Palette.textDim)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(DesignTokens.Space.stackLarge)
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// A raised tile that lights up while held.
private struct ChatSignInPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        configuration.label
            .background(configuration.isPressed ? Palette.highlight : Palette.surfaceRaised, in: shape)
            .overlay { shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline) }
            .contentShape(shape)
    }
}

private struct ChatSignInMark: View {
    let mark: AgentSignInChoices.Mark
    let name: String

    private var agent: String? {
        switch mark {
        case .claude: "claude"
        case .chatGPT: "codex"
        case .google: "gemini"
        case .other: nil
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
        ZStack {
            if let agent {
                shape.fill(AgentIdentity.gradient(for: agent))
            } else {
                shape.fill(Palette.surface)
            }
            Text(agent.map { AgentIdentity.glyph(for: $0) } ?? String(name.prefix(1)))
                .font(Typography.app(16, .bold))
                .foregroundStyle(agent == nil ? Palette.text : Palette.onAccent)
        }
        .frame(width: DesignTokens.Size.control, height: DesignTokens.Size.control)
        .accessibilityHidden(true)
    }
}

private struct ChatSignInKeyMark: View {
    var body: some View {
        Image(systemName: "key")
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(Palette.textDim)
            .frame(width: DesignTokens.Size.control, height: DesignTokens.Size.control)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Every other service omp knows, with a search.
private struct ChatSignInOthers: View {
    let choices: AgentSignInChoices
    let model: ChatSignInModel

    @State private var search = ""
    @FocusState private var searching: Bool

    var body: some View {
        let found = choices.others(matching: search)
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            Button { model.showsOthers = false } label: {
                Label("Which AI should answer?", systemImage: "chevron.left")
            }
            .buttonStyle(.capsule(.plain))
            .accessibilityIdentifier("signin-back")
            TextField("Search", text: $search)
                .modifier(ChatSignInFieldLook(typing: $searching))
                .submitLabel(.done)
                .accessibilityLabel("Search services")
                .accessibilityIdentifier("signin-search")
                .padding(.horizontal, DesignTokens.Space.stackSmall)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(found) { row($0) }
                    if found.isEmpty {
                        Text("Nothing found")
                            .font(Typography.app(14))
                            .foregroundStyle(Palette.textDim)
                            .padding(DesignTokens.Space.stackLarge)
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
        }
        .padding(DesignTokens.Space.stackMedium)
    }

    private func row(_ tile: AgentSignInChoices.Tile) -> some View {
        Button { model.start(tile.id) } label: {
            HStack(spacing: DesignTokens.Space.stackLarge) {
                Text(tile.title)
                    .font(Typography.app(15))
                    .foregroundStyle(Palette.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let detail = tile.detail {
                    Text(detail).font(Typography.app(13)).foregroundStyle(Palette.textDim)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, DesignTokens.Space.stackLarge)
            .padding(.vertical, DesignTokens.Space.stackSmall)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("signin-row-\(tile.id)")
    }
}

// MARK: - One step

/// Drawn from what the machine sent, whatever the service.
private struct ChatSignInStepView: View {
    let step: AgentSignInStep
    let model: ChatSignInModel
    /// The field got the keyboard: bring it into view.
    let onFocus: () -> Void

    @State private var draft = ""
    @FocusState private var typing: Bool

    private var value: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var note: String {
        model.messages.isEmpty ? "You do this once." : "You do this once. Your message is sent right after."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
            ChatSignInHeader(title: step.title, note: note)
            if let code = step.userCode { ChatSignInCode(code: code) }
            if step.page != nil { pageButton }
            if let field = step.field { entry(field) }
            problem
            if step.field == nil { Spinner(label: step.page == nil ? "One moment…" : "Waiting for you on the page…") }
            ChatSignInLeave(model: model)
        }
        .onChange(of: typing) { _, typing in
            if typing { onFocus() }
        }
    }

    private var pageButton: some View {
        Button { model.openPage() } label: {
            Label(step.pageTitle, systemImage: "arrow.up.right")
        }
        .buttonStyle(.capsule(value.isEmpty ? .filled : .secondary, .large, fullWidth: true))
        .accessibilityIdentifier("signin-open")
    }

    @ViewBuilder
    private var problem: some View {
        if let note = model.flow.note {
            ChatSignInProblemText(problem: note)
        } else if step.wasRefused {
            ChatSignInProblemText(problem: .badAnswer)
        }
    }

    private func entry(_ field: AgentSignInStep.Field) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            Text(field.label)
                .font(Typography.app(14))
                .foregroundStyle(Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: DesignTokens.Space.stackMedium) {
                input(field)
                paste
            }
            .id("field")
            if !value.isEmpty || field.allowsEmpty || model.isSubmitting {
                Button("Continue") { send(field) }
                    .buttonStyle(.capsule(.filled, .large, fullWidth: true, busy: model.isSubmitting))
                    .disabled(model.isSubmitting)
                    .accessibilityIdentifier("signin-continue")
            }
        }
    }

    private func input(_ field: AgentSignInStep.Field) -> some View {
        Group {
            if field.isSecret {
                SecureField(field.placeholder, text: $draft)
            } else {
                TextField(field.placeholder, text: $draft)
            }
        }
        .modifier(ChatSignInFieldLook(typing: $typing))
        .submitLabel(.continue)
        .onSubmit { send(field) }
        .privacySensitive()
        .accessibilityLabel(field.label)
        .accessibilityIdentifier("signin-field")
    }

    /// The system's own button: it reads the clipboard only when tapped, without a question.
    private var paste: some View {
        PasteButton(payloadType: String.self) { items in
            Task { @MainActor in
                if let text = items.first { draft = text }
            }
        }
        .labelStyle(.titleAndIcon)
        .tint(Palette.surfaceRaised)
        .buttonBorderShape(.roundedRectangle(radius: DesignTokens.Radius.tile))
        .accessibilityIdentifier("signin-paste")
    }

    /// The field is emptied with the sending: a key or code is kept nowhere.
    private func send(_ field: AgentSignInStep.Field) {
        guard !model.isSubmitting, !value.isEmpty || field.allowsEmpty else { return }
        let value = value
        draft = ""
        typing = false
        model.submit(value)
    }
}

private struct ChatSignInFieldLook: ViewModifier {
    let typing: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
        content
            .focused(typing)
            .font(Typography.app(15))
            .foregroundStyle(Palette.text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            .padding(.horizontal, DesignTokens.Space.stackLarge)
            .frame(minHeight: 44)
            .background(Palette.ground, in: shape)
            .overlay { shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline).allowsHitTesting(false) }
            // The text is lower than the box: without this a tap on the box's edge goes to the
            // nearest button instead, such as the way back above the search.
            .contentShape(shape)
            .onTapGesture { typing.wrappedValue = true }
    }
}

/// The code to type on the page.
private struct ChatSignInCode: View {
    let code: String

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            Text("Type this code on the page:")
                .font(Typography.app(14))
                .foregroundStyle(Palette.textDim)
            HStack(spacing: DesignTokens.Space.stackLarge) {
                Text(code)
                    .font(Typography.machine(22, .semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .textSelection(.enabled)
                    .speechSpellsOutCharacters()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("signin-code")
                Button(copied ? "Copied" : "Copy") {
                    UIPasteboard.general.string = code
                    AppHaptics.selection()
                    copied = true
                }
                .buttonStyle(.capsule(.secondary))
                .accessibilityIdentifier("signin-copy")
            }
        }
    }
}

/// The service's own page, in the system's browser view: the app cannot look into it.
private struct ChatSignInPage: UIViewControllerRepresentable {
    let url: URL
    let onDone: () -> Void

    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let onDone: () -> Void
        init(onDone: @escaping () -> Void) { self.onDone = onDone }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { onDone() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

// MARK: - In the chat

/// The messages that wait, drawn like the user's others with the reason underneath.
struct ChatWaitingMessages: View {
    let model: ChatSignInModel
    /// The conversation has nothing of its own yet.
    let chatIsEmpty: Bool
    let onAction: (ChatSignInAction) -> Void

    @Environment(\.chatTextScale) private var textScale
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        VStack(spacing: 10) {
            if chatIsEmpty, let sent = model.lastSent {
                bubble(sent) { caption("Sent") }
            }
            ForEach(model.shown) { message in
                bubble(message) { footer(message) }
                    .transition(.opacity)
            }
        }
        .onChange(of: chatIsEmpty) { _, isEmpty in
            if !isEmpty { model.forgetSent() }
        }
    }

    private func bubble<Footer: View>(_ message: WaitingMessage, @ViewBuilder footer: () -> Footer) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(message.text)
                .font(Typography.app(16 * textScale))
                .foregroundStyle(Palette.text)
                .lineSpacing(1)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14).padding(.top, 9).padding(.bottom, 10)
                .background { ChatWaitingBubbleShape() }
                .frame(maxWidth: chatPromptBubbleMaxWidth(sizeClass), alignment: .trailing)
                .accessibilityIdentifier("chat-waiting-bubble")
            footer().padding(.trailing, 6)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 40)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-waiting-message")
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(Typography.app(12 * textScale))
            .foregroundStyle(Palette.textDim)
            .accessibilityIdentifier("chat-waiting-caption")
    }

    @ViewBuilder
    private func footer(_ message: WaitingMessage) -> some View {
        HStack(spacing: DesignTokens.Space.stackLarge) {
            caption(model.caption(for: message))
            if !model.isLeaving(message) {
                if model.setup == nil {
                    action(message.isSending ? "Send again" : "Send now", "chat-waiting-send") { onAction(.send(message.id)) }
                }
                action("Take back", "chat-waiting-take-back") { onAction(.takeBack(message.id)) }
            }
        }
    }

    private func action(_ title: String, _ id: String, run: @escaping () -> Void) -> some View {
        Button(title, action: run)
            .font(Typography.app(12 * textScale, .semibold))
            .foregroundStyle(Palette.text)
            .buttonStyle(.plain)
            .contentShape(Rectangle().inset(by: -14))
            .accessibilityIdentifier(id)
    }
}

/// The chat's own bubble (`GramBubble` with its tail).
private struct ChatWaitingBubbleShape: View {
    var body: some View {
        RoundedRectangle(cornerRadius: GramBubble.radius, style: .continuous)
            .fill(GramBubble.inFill)
            .overlay(alignment: .bottomTrailing) {
                BubbleTail()
                    .fill(GramBubble.inFill)
                    .frame(width: 24, height: 22)
                    .scaleEffect(x: -1, y: 1)
                    .offset(x: 6)
            }
            .accessibilityHidden(true)
    }
}
