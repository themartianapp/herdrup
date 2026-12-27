import Combine
import HerdrKit
import SwiftUI

/// App-wide voice commands ("open <agent>", "tell <agent> <message> [press enter]", "cancel").
///
/// Two ways in:
/// - **No composer on screen** (home, Settings, Gram list): a DJI Mic press that no composer takes
///   starts a command capture here, with the voice island at the top of the window
///   (`VoiceIslandHUD`). The second press, Done on the island, or invoking the Shortcut or
///   Control Center control again ends it
///   (the same toggle as a composer, `DJIMicTogglePolicy`), then the transcript is decided
///   (`VoiceCommandDecider`) against the live agents. Anything that is not a command shows "Didn't
///   catch a command" and is dropped: nothing is ever sent from here.
/// - **A composer is dictating**: `MicButton` decides its hardware-started transcript itself and
///   hands open/tell/picker/notice results to ``execute(_:)``.
///
/// Every capture is tied to the scope (machine and session) it started in: a scope change cancels
/// it, and a result or a picked agent from another scope acts on nothing.
///
/// `startCapture(source:)` is the single entry point: the DJI Mic, the "Tap to dictate"
/// notification a background press posts, the "Dictate to herdrup" App Intent, and the voice
/// shortcut on a hardware keyboard (`VoiceKeyboardShortcutStore`). It needs no
/// view; a request that launched the app waits (`VoiceCaptureRequestPolicy`) for HerdrUp to be
/// active, uncovered, and the roster to load.
///
/// "Uncovered" is read from the window (`windowIsCovered`), not reported by presenters: the HUD
/// and the screen a result opens sit under anything presented over the root (a sheet, a
/// full-screen cover, an alert, a system picker), so no command capture runs, decides, or offers
/// its picker behind one, whichever view presented it.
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
        /// Several agents fit: the reader picks one, or nothing happens. `note` shows once they did.
        case choose(id: UUID, picker: VoiceCommandPicker, note: String?)

        var id: UUID {
            switch self {
            case .message(let id, _), .choose(let id, _, _): return id
            }
        }
    }

    /// Text a "tell" puts into an agent's composer once its pane takes it (`takeDraft(for:)`).
    struct ComposerDraft: Equatable {
        let text: String
        let submit: Bool
        let scope: VoiceCommandScope?
        let createdAt: Date
    }

    /// A start request waiting for HerdrUp to become active, uncovered, or the roster to load.
    private struct PendingRequest {
        let source: VoiceCaptureSource
        let requestedAt: Date
    }

    /// How long a pane handoff waits for its pane: one that never mounted (the agent left) must
    /// not land in a later visit.
    private static let handoffLifetime: TimeInterval = 15

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var liveTranscript = ""
    @Published private(set) var feedback: Feedback? {
        didSet { updateCoverWatch() }
    }
    /// The owner home's machine and session; nil before a home first reports.
    @Published private(set) var scope: VoiceCommandScope?
    /// The connected host's live agents, with their aliases.
    @Published private(set) var agents: [VoiceAgent] = []
    @Published private(set) var aliases = VoiceAgentAliases()
    /// The command capture's input level and timer, for the island's waveform and glow
    /// (`VoiceIslandHUD`), fed from the dictator's `levelHandler` as a composer's meter is.
    let meter = VoiceLevelMeter()
    /// The pane an "open"/"tell" just fronted; that pane takes its handoff (`takeChatRequest`,
    /// `takeDraft`). A pane that mounts later takes it on appear.
    let paneHandoff = PassthroughSubject<String, Never>()

    private let defaults: UserDefaults
    private var roster: [AgentInfo] = []
    /// Created on the first capture, so launching the app never builds an audio engine.
    private var dictator: SpeechDictator?
    private var cancellables: Set<AnyCancellable> = []
    /// From `startCapture` until its transcript is decided; a cancel clears it first, so the idle
    /// that follows a cancel decides nothing.
    private var capture: VoiceCapture? {
        didSet { updateCoverWatch() }
    }
    /// What started the running capture; the island names the DJI Mic when it was the transmitter.
    @Published private(set) var captureSource: VoiceCaptureSource?
    private var drafts: [String: ComposerDraft] = [:]
    private var chatRequests: [String: Date] = [:]
    private var noticeTask: Task<Void, Never>?
    private var pendingRequest: PendingRequest? {
        didSet { updateCoverWatch() }
    }
    private var pendingDeadline: Task<Void, Never>?
    /// Watches the window for presentations while something here would sit behind one.
    private var coverWatch: Task<Void, Never>?
    #if DEBUG
    /// `HERDR_MOCK_VOICE_TRANSCRIPT=<text>` (UI tests): the first roster report requests a
    /// capture, as a DJI Mic press's "Tap to dictate" notification does, that hears `<text>`
    /// without the microphone (`beginMockCapture`). Its notices stay until dismissed or
    /// replaced, so a screenshot never races their expiry.
    private static let mockTranscript = UITestConfig.environment["HERDR_MOCK_VOICE_TRANSCRIPT"]
    /// `HERDR_MOCK_VOICE_HOLD=1`: the mock capture keeps listening until Done or Cancel.
    private static let mockHoldsListening = UITestConfig.environment["HERDR_MOCK_VOICE_HOLD"] == "1"
    /// `HERDR_MOCK_VOICE_MANUAL=1`: no capture is requested by itself; a real trigger (the
    /// keyboard shortcut) starts one, which then hears the mock transcript.
    private static let mockWaitsForTrigger = UITestConfig.environment["HERDR_MOCK_VOICE_MANUAL"] == "1"
    private var mockRequested = false
    #endif

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isCapturing: Bool { phase != .idle }
    var matcher: AgentNameMatcher { AgentNameMatcher(agents: agents) }

    /// The machine the aliases are stored under: the last home's, also while a cover hides it.
    private var aliasHost: String { scope?.host ?? "" }

    /// `context` plus the agent names and aliases, for `contextualStrings` and the cloud prompt.
    func context(adding context: VoiceContext = .empty) -> VoiceContext {
        var context = context
        context.knownTerms += VoiceAgentAliases.vocabulary(for: agents)
        return context
    }

    // MARK: - Roster and aliases

    /// The owner home reports the displayed roster and its scope. A new scope ends whatever the
    /// old one had in flight: the running capture, the picker, and handoffs no pane took.
    func updateRoster(_ roster: [AgentInfo], scope: VoiceCommandScope) {
        if scope != self.scope {
            if self.scope != nil { leaveScope() }
            if scope.host != self.scope?.host {
                aliases = VoiceAgentAliases.load(from: defaults, host: scope.host)
            }
            self.scope = scope
        }
        self.roster = roster
        rebuildAgents()
        #if DEBUG
        if Self.mockTranscript != nil, !Self.mockWaitsForTrigger, !mockRequested {
            mockRequested = true
            // The notification's launch grace holds the request until HerdrUp is active and
            // the agents are in, as when a press launched the app.
            startCapture(source: .notification)
            return
        }
        #endif
        servicePendingRequest(isAppActive: UIApplication.shared.applicationState == .active)
    }

    /// The home left the screen: no agents to name until it reports again. The scope stays, so a
    /// return to the same session keeps its handoffs.
    func clearRoster() {
        roster = []
        rebuildAgents()
    }

    @discardableResult
    func addAlias(_ alias: String, for agentName: String) -> Bool {
        guard aliases.add(alias, for: agentName) else { return false }
        aliases.save(to: defaults, host: aliasHost)
        rebuildAgents()
        return true
    }

    func removeAlias(_ alias: String, for agentName: String) {
        aliases.remove(alias, for: agentName)
        aliases.save(to: defaults, host: aliasHost)
        rebuildAgents()
    }

    /// The roster row behind a voice agent: the picker's avatar and machine.
    func rosterAgent(for agent: VoiceAgent) -> AgentInfo? {
        roster.first { $0.paneID == agent.id }
    }

    private func rebuildAgents() {
        let rebuilt = aliases.voiceAgents(from: roster)
        if rebuilt != agents { agents = rebuilt }
    }

    private func leaveScope() {
        drafts = [:]
        chatRequests = [:]
        let pickerUp: Bool
        if case .choose = feedback { pickerUp = true } else { pickerUp = false }
        guard capture != nil || pickerUp else { return }
        cancelCapture()
        show(.scopeChanged)
    }

    // MARK: - Presentations over the window

    /// Something is presented over the foreground window's root: every SwiftUI sheet,
    /// full-screen cover, alert, and confirmation dialog, and every system picker, presents a
    /// view controller there, so a new presenter cannot forget to count.
    private var windowIsCovered: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .contains { $0.rootViewController?.presentedViewController != nil }
    }

    private var pickerIsUp: Bool {
        if case .choose = feedback { return true }
        return false
    }

    /// Watches the window while a capture runs, the picker shows, or a request is held: UIKit
    /// announces no presentation, and these are short-lived, so a light poll stands in.
    private func updateCoverWatch() {
        guard capture != nil || pickerIsUp || pendingRequest != nil else {
            coverWatch?.cancel()
            coverWatch = nil
            return
        }
        guard coverWatch == nil else { return }
        coverWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self else { return }
                self.checkCover()
            }
        }
    }

    /// A presentation appearing cancels a running capture and closes the picker (both would sit
    /// behind it); once nothing covers the window a held request is served.
    private func checkCover() {
        if windowIsCovered {
            if capture != nil { cancelCapture() }
            if pickerIsUp { dismissNotice() }
        } else if pendingRequest != nil {
            servicePendingRequest(isAppActive: UIApplication.shared.applicationState == .active)
        }
    }

    // MARK: - Capture

    /// Starts dictating. A composer on screen takes it as its own DJI Mic press (plain speech goes
    /// into the field); otherwise a command capture with the listening notice starts. A Shortcut or
    /// Control Center request while a command capture listens finishes it instead. A request that
    /// launched or foregrounded the app is held until HerdrUp is active, uncovered, and has agents.
    func startCapture(source: VoiceCaptureSource) {
        pendingRequest = PendingRequest(source: source, requestedAt: Date())
        servicePendingRequest(isAppActive: UIApplication.shared.applicationState == .active)
    }

    private var activity: VoiceCaptureActivity {
        var engine = dictator?.state ?? .idle
        #if DEBUG
        // The mock capture listens without the engine.
        if Self.mockTranscript != nil, phase == .listening { engine = .recording }
        #endif
        return VoiceCaptureActivity(engine: engine, hasCapture: capture != nil)
    }

    private func servicePendingRequest(isAppActive: Bool) {
        guard let request = pendingRequest else { return }
        let running = activity
        // A capture whose engine stopped without deciding it would otherwise read as running.
        if running == .none, capture != nil {
            capture = nil
            captureSource = nil
            phase = .idle
        }
        let decision = VoiceCaptureRequestPolicy.decide(
            source: request.source,
            requestedAt: request.requestedAt,
            now: Date(),
            isAppActive: isAppActive,
            running: running,
            isObscured: windowIsCovered,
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
        case .finishRunning:
            clearPendingRequest()
            stopCapture()
        case .drop(let reason):
            clearPendingRequest()
            switch reason {
            case .busy, .notActive, .obscured: break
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
        capture = VoiceCapture(scope: scope)
        captureSource = source
        feedback = nil
        meter.begin()
        #if DEBUG
        if let transcript = Self.mockTranscript {
            meter.seedForUITests()
            beginMockCapture(transcript: transcript)
            return
        }
        #endif
        liveTranscript = ""
        ensureDictator().start(context: context())
    }

    #if DEBUG
    /// A command capture without the microphone: listening with `transcript` as the live text,
    /// then decided as when the second press ends a capture (unless `HERDR_MOCK_VOICE_HOLD`,
    /// which waits for Done). Cancel drops it like a real one.
    private func beginMockCapture(transcript: String) {
        liveTranscript = transcript
        phase = .listening
        guard !Self.mockHoldsListening, let id = capture?.id else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, self.capture?.id == id else { return }
            self.decideCapture(transcript: transcript, isFinal: true)
        }
    }
    #endif

    /// Ends the capture and decides what was said (Done, the second press, a second invocation).
    func stopCapture() {
        #if DEBUG
        if let transcript = Self.mockTranscript {
            if capture != nil { decideCapture(transcript: transcript, isFinal: true) }
            return
        }
        #endif
        dictator?.stop()
    }

    /// Only a deliberate HUD Cancel drops speech. A presentation, pane change or
    /// interruption must not silently erase a recording, or act on it as a command.
    func cancelCapture(discard: Bool = false) {
        capture = nil
        captureSource = nil
        let wasBusy = dictator?.isBusy == true
        dictator?.cancel(discardCommand: discard)
        phase = .idle
        liveTranscript = ""
        if wasBusy, !discard, dictator?.unfinishedClip != nil {
            show("Recording kept in Settings → Voice until you quit.")
        }
    }

    /// A DJI Mic press no composer took, or any press while a capture is running.
    func handleButtonPress() {
        switch DJIMicTogglePolicy.action(for: dictator?.state ?? .idle) {
        case .start: startCapture(source: .djiMic)
        case .stop: stopCapture()
        case .ignore: break
        }
    }

    /// The transmitter disconnected: a capture it started ends (and is decided), like a composer's.
    func handleHardwareLinkLost() {
        guard captureSource?.endsOnHardwareLinkLoss == true else { return }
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
        let meter = meter
        dictator.levelHandler = { level in meter.push(level) }
        // The timer runs from the start through transcribing; a session that ends stops it.
        // The current state (idle, while `beginCommandCapture` has just begun the meter) is skipped.
        dictator.$state
            .dropFirst()
            .removeDuplicates()
            .sink { state in
                switch state {
                case .idle, .denied, .unavailable: meter.end()
                case .requesting, .recording, .transcribing: break
                }
            }
            .store(in: &cancellables)
        dictator.$transcript
            .combineLatest(dictator.$livePreview)
            .map { transcript, preview in transcript.isEmpty ? preview : transcript }
            .removeDuplicates()
            .sink { [weak self] text in self?.liveTranscript = text }
            .store(in: &cancellables)
        // Every assignment, repeats included: a start that fails the same way as the last one
        // (`.unavailable` again) must still end its capture and say why.
        dictator.$state
            .sink { [weak self] state in self?.dictatorStateChanged(to: state) }
            .store(in: &cancellables)
        // The command capture is decided from the session's outcome, which carries its own text
        // and settledness. A cancel clears `capture` first, so its outcome decides nothing.
        dictator.$outcome
            .compactMap { $0 }
            .sink { [weak self] outcome in
                guard let self, self.capture != nil else { return }
                if let note = outcome.note, !outcome.isFinal {
                    self.capture = nil
                    self.captureSource = nil
                    self.liveTranscript = ""
                    self.show(note)
                    return
                }
                self.decideCapture(transcript: outcome.transcript, isFinal: outcome.isFinal, note: outcome.note)
            }
            .store(in: &cancellables)
        return dictator
    }

    private func dictatorStateChanged(to state: SpeechDictationState) {
        switch state {
        case .requesting, .recording:
            phase = .listening
        case .transcribing:
            phase = .transcribing
        case .idle:
            phase = .idle
        case .denied, .unavailable:
            phase = .idle
            capture = nil
            captureSource = nil
            DispatchQueue.main.async { [weak self] in
                self?.show(self?.dictator?.note ?? "Dictation isn't available right now")
            }
        }
    }

    /// A command capture ended: decide what it heard, in the scope it started in. One that ends
    /// under a presentation acts on nothing: its result would open a screen behind it.
    private func decideCapture(transcript: String, isFinal: Bool, note: String? = nil) {
        guard let capture else { return }
        self.capture = nil
        captureSource = nil
        phase = .idle
        guard !windowIsCovered else { return }
        if isFinal { dictator?.didDeliverTranscript() }
        execute(VoiceCommandDecider.decide(
            capture: capture,
            transcript: transcript,
            transcriptIsFinal: isFinal,
            matcher: matcher,
            currentScope: scope,
            surface: .commandCapture,
            policy: .owner
        ), note: note)
    }

    // MARK: - Acting

    /// Carries out a decided command. Open, tell, the picker and notices act here; leaving text
    /// in or sending it from a composer is that composer's (`MicButton`). `note` is what the
    /// finished session has to say besides (`SpeechDictator.limitNote`).
    func execute(_ action: VoiceCommandAction, note: String? = nil) {
        switch action {
        case .open(let agent):
            dismissNotice()
            open(agent, draft: nil)
            if let note { show(note) }
        case .tell(let agent, let message, let send):
            dismissNotice()
            open(agent, draft: ComposerDraft(text: message, submit: send, scope: scope, createdAt: Date()))
            if let note { show(note) }
        case .picker(let picker):
            noticeTask?.cancel()
            feedback = .choose(id: UUID(), picker: picker, note: note)
            AppHaptics.notification(.warning)
            expireNotice(after: 10)
        case .notice(let notice):
            show(notice, note: note)
        case .submitToActive, .draft, .unsent:
            break
        }
    }

    /// The reader picked an agent from the picker: still the capture's scope, still connected.
    func choose(_ choice: VoiceCommandChoice) {
        guard case .choose(_, let picker, let note) = feedback else { return }
        execute(VoiceCommandDecider.choose(choice, from: picker, matcher: matcher, currentScope: scope), note: note)
    }

    func dismissNotice() {
        noticeTask?.cancel()
        feedback = nil
    }

    /// The draft a "tell" left for `paneID`, once: only while fresh and in the current scope.
    func takeDraft(for paneID: String) -> ComposerDraft? {
        guard let draft = drafts.removeValue(forKey: paneID),
              draft.scope == scope,
              Date().timeIntervalSince(draft.createdAt) < Self.handoffLifetime else { return nil }
        return draft
    }

    /// True once after an "open"/"tell" fronted `paneID`: the page shows Chat.
    func takeChatRequest(for paneID: String) -> Bool {
        guard let requestedAt = chatRequests.removeValue(forKey: paneID) else { return false }
        return Date().timeIntervalSince(requestedAt) < Self.handoffLifetime
    }

    /// Fronts the agent's pane through the same path as a tapped notification (`applyDeepLink`):
    /// it waits for the roster and selects the Agents tab. The page opens in Chat (the session
    /// choice a page reads when it mounts, and `takeChatRequest` for a page already on screen);
    /// an agent without a transcript still falls back to its terminal (`ChatPreference.resolved`).
    /// An open without a message drops an older draft for the same pane.
    private func open(_ agent: VoiceAgent, draft: ComposerDraft?) {
        AppHaptics.selection()
        ChatPreference.remember(paneID: agent.id, mode: .chat)
        chatRequests[agent.id] = Date()
        drafts[agent.id] = draft
        PushCenter.shared.tapped(paneID: agent.id)
        paneHandoff.send(agent.id)
    }

    func show(_ notice: VoiceCommandNotice, note: String? = nil) {
        show([notice.text, note].compactMap { $0 }.joined(separator: "\n"))
    }

    func show(_ text: String) {
        noticeTask?.cancel()
        feedback = .message(id: UUID(), text: text)
        expireNotice(after: 2.5)
    }

    private func expireNotice(after seconds: Double) {
        #if DEBUG
        if Self.mockTranscript != nil || SpeechDictator.limitFixture != nil { return }
        #endif
        guard let id = feedback?.id else { return }
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.feedback?.id == id else { return }
            self.feedback = nil
        }
    }
}

/// The command capture's listening state, its result, and the ambiguity picker, at the top of the
/// window above every screen: the black island (`VoiceIslandHUD`).
struct VoiceCommandHUD: View {
    @ObservedObject private var center = VoiceCommandCenter.shared

    var body: some View {
        VoiceIslandHUD(content: content, center: center)
    }

    private var content: VoiceIslandHUD.Content? {
        let heard = center.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        switch center.phase {
        case .listening: return heard.isEmpty ? .waiting : .hearing(heard)
        case .transcribing: return .transcribing(heard)
        case .idle:
            switch center.feedback {
            case .message(_, let text): return .message(text)
            case .choose(_, let picker, _): return .picker(picker)
            case nil: return nil
            }
        }
    }
}
