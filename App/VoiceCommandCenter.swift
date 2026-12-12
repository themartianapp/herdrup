import Combine
import HerdrKit
import SwiftUI

/// App-wide voice commands ("open <agent>", "tell <agent> <message> [press enter]", "cancel").
///
/// Two ways in:
/// - **No composer on screen** (home, Settings, Gram list): a DJI Mic press that no composer takes
///   starts a command capture here, with a listening notice at the top of the window. The second
///   press ends it (the same edge semantics as a composer, `DJIMicTogglePolicy`), then the transcript
///   is resolved against the live agents. Anything that is not a command shows "Didn't catch a
///   command" and is dropped: nothing is ever sent from here.
/// - **A composer is dictating**: `MicButton` resolves its hardware-started transcript itself and
///   hands open/tell/ambiguous results to ``perform(_:)``.
///
/// `startCapture(source:)` is the single entry point: the DJI Mic, the "Tap to dictate"
/// notification a background press posts, and the "Dictate to herdrup" App Intent. It needs no
/// view; a request that launched the app waits (`VoiceCaptureRequestPolicy`) for HerdrUp to be
/// active and the roster to load.
@MainActor
final class VoiceCommandCenter: ObservableObject {
    static let shared = VoiceCommandCenter()

    enum Phase: Equatable {
        case idle
        case listening
        case transcribing
    }

    enum Feedback: Equatable, Identifiable {
        /// A short non-blocking line that expires by itself.
        case message(id: UUID, text: String)
        /// Several agents fit: the reader picks one, or nothing happens.
        case choose(id: UUID, heard: String, choices: [VoiceCommandChoice])

        var id: UUID {
            switch self {
            case .message(let id, _), .choose(let id, _, _): return id
            }
        }
    }

    /// Text a "tell" puts into an agent's composer once its pane is mounted.
    struct ComposerDraft: Equatable {
        let id = UUID()
        let paneID: String
        let text: String
        let submit: Bool
        let createdAt = Date()

        /// A draft whose pane never mounted (the agent left) must not land in a later visit.
        var isFresh: Bool { Date().timeIntervalSince(createdAt) < 15 }
    }

    /// "open"/"tell" put the agent's page in Chat, also when that page is already on screen.
    struct ChatRequest: Equatable {
        let id = UUID()
        let paneID: String
    }

    /// A start request waiting for HerdrUp to become active or the roster to load.
    private struct PendingRequest {
        let source: VoiceCaptureSource
        let requestedAt: Date
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var liveTranscript = ""
    @Published private(set) var feedback: Feedback?
    @Published private(set) var pendingDraft: ComposerDraft?
    @Published private(set) var chatRequest: ChatRequest?
    /// The connected host's live agents, with their aliases.
    @Published private(set) var agents: [VoiceAgent] = []
    @Published private(set) var aliases = VoiceAgentAliases()
    @Published private(set) var hostKey = ""

    private let defaults: UserDefaults
    private var roster: [AgentInfo] = []
    /// Created on the first capture, so launching the app never builds an audio engine.
    private var dictator: SpeechDictator?
    private var cancellables: Set<AnyCancellable> = []
    private var previousState: SpeechDictationState = .idle
    /// True from `startCapture` until its transcript is resolved; a cancel clears it first, so the
    /// idle that follows a cancel resolves nothing.
    private var awaitingTranscript = false
    private var source: VoiceCaptureSource?
    private var noticeTask: Task<Void, Never>?
    private var pendingRequest: PendingRequest?
    private var pendingDeadline: Task<Void, Never>?
    #if DEBUG
    /// `HERDR_MOCK_VOICE_TRANSCRIPT=<text>` (UI tests): the first roster report requests a
    /// capture, as a DJI Mic press's "Tap to dictate" notification does, that hears `<text>`
    /// without the microphone (`beginMockCapture`). Its notices stay until dismissed or
    /// replaced, so a screenshot never races their expiry.
    private static let mockTranscript = ProcessInfo.processInfo.environment["HERDR_MOCK_VOICE_TRANSCRIPT"]
    /// `HERDR_MOCK_VOICE_HOLD=1`: the mock capture keeps listening until Cancel.
    private static let mockHoldsListening = ProcessInfo.processInfo.environment["HERDR_MOCK_VOICE_HOLD"] == "1"
    private var mockRequested = false
    #endif

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isCapturing: Bool { phase != .idle }
    var matcher: AgentNameMatcher { AgentNameMatcher(agents: agents) }

    /// `context` plus the agent names and aliases, for `contextualStrings` and the cloud prompt.
    func context(adding context: VoiceContext = .empty) -> VoiceContext {
        var context = context
        context.knownTerms += VoiceAgentAliases.vocabulary(for: agents)
        return context
    }

    // MARK: - Roster and aliases

    /// The home view reports the displayed roster; an empty host key means not connected.
    func updateRoster(_ roster: [AgentInfo], hostKey: String) {
        if hostKey != self.hostKey {
            self.hostKey = hostKey
            aliases = VoiceAgentAliases.load(from: defaults, host: hostKey)
        }
        self.roster = roster
        rebuildAgents()
        #if DEBUG
        if Self.mockTranscript != nil, !mockRequested {
            mockRequested = true
            // The notification's launch grace holds the request until HerdrUp is active and
            // the agents are in, as when a press launched the app.
            startCapture(source: .notification)
            return
        }
        #endif
        servicePendingRequest(isAppActive: UIApplication.shared.applicationState == .active)
    }

    @discardableResult
    func addAlias(_ alias: String, for agentName: String) -> Bool {
        guard aliases.add(alias, for: agentName) else { return false }
        aliases.save(to: defaults, host: hostKey)
        rebuildAgents()
        return true
    }

    func removeAlias(_ alias: String, for agentName: String) {
        aliases.remove(alias, for: agentName)
        aliases.save(to: defaults, host: hostKey)
        rebuildAgents()
    }

    private func rebuildAgents() {
        let rebuilt = aliases.voiceAgents(from: roster)
        if rebuilt != agents { agents = rebuilt }
    }

    // MARK: - Capture

    /// Starts dictating. A composer on screen takes it as its own DJI Mic press (plain speech goes
    /// into the field); otherwise a command capture with the listening notice starts. A request
    /// that launched or foregrounded the app is held until HerdrUp is active and has agents.
    func startCapture(source: VoiceCaptureSource) {
        pendingRequest = PendingRequest(source: source, requestedAt: Date())
        servicePendingRequest(isAppActive: UIApplication.shared.applicationState == .active)
    }

    private func servicePendingRequest(isAppActive: Bool) {
        guard let request = pendingRequest else { return }
        let decision = VoiceCaptureRequestPolicy.decide(
            source: request.source,
            requestedAt: request.requestedAt,
            now: Date(),
            isAppActive: isAppActive,
            isIdle: phase == .idle && dictator?.isBusy != true,
            hasActiveComposer: DJIMicController.shared.hasActiveComposer,
            hasAgents: !agents.isEmpty
        )
        switch decision {
        case .wait(let until):
            scheduleDeadline(until)
            return
        case .start(let route):
            clearPendingRequest()
            switch route {
            case .composer:
                if !DJIMicController.shared.dispatchStartToActiveComposer() {
                    beginCommandCapture(source: request.source)
                }
            case .commandCapture:
                beginCommandCapture(source: request.source)
            }
        case .drop(let reason):
            clearPendingRequest()
            switch reason {
            case .busy, .notActive: break
            case .noAgents: show("Connect to a machine to use voice commands")
            }
        }
    }

    private func scheduleDeadline(_ deadline: Date) {
        guard pendingDeadline == nil else { return }
        let delay = max(0, deadline.timeIntervalSinceNow)
        pendingDeadline = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.pendingDeadline = nil
            self.servicePendingRequest(isAppActive: UIApplication.shared.applicationState == .active)
        }
    }

    private func clearPendingRequest() {
        pendingRequest = nil
        pendingDeadline?.cancel()
        pendingDeadline = nil
    }

    private func beginCommandCapture(source: VoiceCaptureSource) {
        #if DEBUG
        if let transcript = Self.mockTranscript {
            beginMockCapture(source: source, transcript: transcript)
            return
        }
        #endif
        let dictator = ensureDictator()
        self.source = source
        feedback = nil
        liveTranscript = ""
        awaitingTranscript = true
        dictator.start(context: context())
    }

    #if DEBUG
    /// A command capture without the microphone: listening with `transcript` as the live text,
    /// then resolved as when the second press ends a capture (unless `HERDR_MOCK_VOICE_HOLD`).
    /// Cancel drops it like a real one.
    private func beginMockCapture(source: VoiceCaptureSource, transcript: String) {
        self.source = source
        feedback = nil
        liveTranscript = transcript
        awaitingTranscript = true
        phase = .listening
        guard !Self.mockHoldsListening else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, self.awaitingTranscript else { return }
            self.awaitingTranscript = false
            self.source = nil
            self.phase = .idle
            self.finishCapture(transcript)
        }
    }
    #endif

    /// Ends the capture and resolves what was said.
    func stopCapture() {
        dictator?.stop()
    }

    /// Ends the capture and drops what was said.
    func cancelCapture() {
        awaitingTranscript = false
        dictator?.cancel()
        phase = .idle
        liveTranscript = ""
        source = nil
    }

    /// A DJI Mic press no composer took, or any press while a capture is running.
    func handleButtonPress(_ edge: DJIMicButtonEdge) {
        switch DJIMicTogglePolicy.action(for: dictator?.state ?? .idle, edge: edge) {
        case .start: startCapture(source: .djiMic)
        case .stop: stopCapture()
        case .ignore: break
        }
    }

    /// The transmitter disconnected: a capture it started ends (and resolves), like a composer's.
    func handleHardwareLinkLost() {
        guard source?.endsOnHardwareLinkLoss == true else { return }
        if DJIMicTogglePolicy.disconnectAction(for: dictator?.state ?? .idle, startedByHardware: true) == .stop {
            stopCapture()
        }
    }

    /// Never listen in the background: leaving the foreground drops the capture. Becoming active
    /// carries out a start request that launched the app.
    func handleScenePhase(_ phase: ScenePhase) {
        if phase != .active, isCapturing { cancelCapture() }
        if phase == .active { servicePendingRequest(isAppActive: true) }
    }

    private func ensureDictator() -> SpeechDictator {
        if let dictator { return dictator }
        let dictator = SpeechDictator()
        self.dictator = dictator
        dictator.$transcript
            .sink { [weak self] text in self?.liveTranscript = text }
            .store(in: &cancellables)
        dictator.$state
            .removeDuplicates()
            .sink { [weak self] state in self?.dictatorStateChanged(to: state) }
            .store(in: &cancellables)
        return dictator
    }

    private func dictatorStateChanged(to state: SpeechDictationState) {
        let wasBusy = previousState == .recording || previousState == .requesting || previousState == .transcribing
        previousState = state
        switch state {
        case .requesting, .recording:
            phase = .listening
        case .transcribing:
            phase = .transcribing
        case .idle:
            phase = .idle
            guard wasBusy, awaitingTranscript else { return }
            awaitingTranscript = false
            source = nil
            // `@Published` emits before the new value is stored; read the transcript after it lands.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.finishCapture(self.dictator?.transcript ?? "")
            }
        case .denied, .unavailable:
            phase = .idle
            awaitingTranscript = false
            source = nil
            DispatchQueue.main.async { [weak self] in
                self?.show(self?.dictator?.note ?? "Dictation isn't available right now")
            }
        }
    }

    private func finishCapture(_ transcript: String) {
        let resolution = VoiceCommandResolver.resolve(transcript, matcher: matcher)
        switch resolution {
        case .open, .tell, .ambiguous:
            perform(resolution)
        case .cancel:
            show("Cancelled")
        case .dictation, .submit, .noAgent:
            // No composer to take dictation: never send, never guess.
            show("Didn't catch a command")
        }
    }

    // MARK: - Acting

    /// Carries out a resolved command. Only open, tell and ambiguous act here; the rest belong to a
    /// composer and are ignored.
    func perform(_ resolution: VoiceCommandResolution) {
        switch resolution {
        case .open(let match):
            feedback = nil
            open(match.agent)
        case .tell(let match, let message, let submit):
            feedback = nil
            open(match.agent)
            pendingDraft = ComposerDraft(paneID: match.agent.id, text: message, submit: submit)
        case .ambiguous(let choices):
            noticeTask?.cancel()
            let heard = choices.first?.match.query ?? ""
            feedback = .choose(id: UUID(), heard: heard, choices: choices)
            AppHaptics.notification(.warning)
            expireNotice(after: 10)
        case .dictation, .submit, .cancel, .noAgent:
            break
        }
    }

    /// The reader picked an agent from the ambiguity notice.
    func choose(_ choice: VoiceCommandChoice) {
        perform(VoiceCommandResolver.apply(choice))
    }

    func dismissNotice() {
        noticeTask?.cancel()
        feedback = nil
    }

    /// The pane `draft.paneID` took the draft.
    func consumeDraft(_ id: UUID) {
        if pendingDraft?.id == id { pendingDraft = nil }
    }

    /// The page `request.paneID` switched to Chat.
    func consumeChatRequest(_ id: UUID) {
        if chatRequest?.id == id { chatRequest = nil }
    }

    /// Fronts the agent's pane through the same path as a tapped notification (`applyDeepLink`):
    /// it waits for the roster and selects the Agents tab. The page opens in Chat (the session
    /// choice a page reads when it mounts, and `chatRequest` for a page already on screen);
    /// an agent without a transcript still falls back to its terminal (`ChatPreference.resolved`).
    private func open(_ agent: VoiceAgent) {
        AppHaptics.selection()
        ChatPreference.remember(paneID: agent.id, mode: .chat)
        chatRequest = ChatRequest(paneID: agent.id)
        PushCenter.shared.tapped(paneID: agent.id)
    }

    private func show(_ text: String) {
        noticeTask?.cancel()
        feedback = .message(id: UUID(), text: text)
        expireNotice(after: 2.5)
    }

    private func expireNotice(after seconds: Double) {
        #if DEBUG
        if Self.mockTranscript != nil { return }
        #endif
        guard let id = feedback?.id else { return }
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.feedback?.id == id else { return }
            self.feedback = nil
        }
    }
}

/// The command capture's listening line, its result, and the ambiguity picker, at the top of the
/// window above every screen. Built from `Notice` so it reads like the app's other toasts.
struct VoiceCommandHUD: View {
    @ObservedObject private var center = VoiceCommandCenter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if center.phase != .idle {
                Notice(
                    listeningText,
                    mark: center.phase == .transcribing ? .working : .status(.working),
                    textIdentifier: "voice-command-listening",
                    action: Notice.Action(title: "Cancel", identifier: "voice-command-cancel") {
                        center.cancelCapture()
                    }
                )
                .transition(AppMotion.searchBarTransition(reduceMotion: reduceMotion))
            } else if let feedback = center.feedback {
                switch feedback {
                case .message(_, let text):
                    Notice(text, textIdentifier: "voice-command-notice")
                        .transition(AppMotion.searchBarTransition(reduceMotion: reduceMotion))
                case .choose(_, let heard, let choices):
                    VoiceCommandPicker(heard: heard, choices: choices)
                        .transition(AppMotion.searchBarTransition(reduceMotion: reduceMotion))
                }
            }
        }
        .padding(.top, DesignTokens.Space.stackSmall)
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: center.phase)
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: center.feedback)
    }

    private var listeningText: String {
        let heard = center.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        switch center.phase {
        case .transcribing: return heard.isEmpty ? "Transcribing…" : heard
        case .listening, .idle: return heard.isEmpty ? "Listening for a command…" : heard
        }
    }
}

/// "Which agent?" with one capsule per candidate and Cancel; picking runs the command for it.
private struct VoiceCommandPicker: View {
    let heard: String
    let choices: [VoiceCommandChoice]
    @ObservedObject private var center = VoiceCommandCenter.shared

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            Text(heard.isEmpty ? "Which agent?" : "Which agent is \u{201C}\(heard)\u{201D}?")
                .font(Typography.app(DesignTokens.Text.PillDetail.size))
                .foregroundStyle(Palette.text)
                .lineLimit(2)
                .accessibilityIdentifier("voice-command-picker-title")
            ForEach(choices, id: \.self) { choice in
                Button(choice.match.agent.name) { center.choose(choice) }
                    .buttonStyle(.capsule(.text, .compact))
                    .accessibilityIdentifier("voice-command-choice-\(choice.match.agent.name)")
            }
            Button("Cancel") { center.dismissNotice() }
                .buttonStyle(.capsule(.text, .compact))
                .accessibilityIdentifier("voice-command-picker-cancel")
        }
        .padding(.horizontal, DesignTokens.Space.rowTrail)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(Palette.surface))
        .overlay(shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .accessibilityElement(children: .contain)
        .onAppear { AccessibilityNotification.Announcement("Which agent?").post() }
    }
}
