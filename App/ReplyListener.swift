import AVFoundation
import Combine
import Foundation
import HerdrKit
import MediaPlayer

/// Plays agent replies aloud on demand (never autoplays).
///
/// With an OpenRouter API key in Keychain: rewrites the reply into a spoken script
/// (`google/gemini-3.1-flash-lite`), synthesizes MP3 audio (`hexgrad/kokoro-82m`), caches the
/// bytes in memory (LRU 8), and plays them through `AVAudioPlayer` with live rate control.
/// Without a key: shows a setup notice pointing to Settings › Voice, with an option to read
/// cleaned plain text via `AVSpeechSynthesizer` for free on-device.
@MainActor
final class ReplyListener: ObservableObject {
    static let shared = ReplyListener()

    enum State: Equatable {
        case idle
        case preparing
        case playing
        case paused
        case needsSetup
        case failed(String)

        var isActive: Bool { self != .idle }
    }

    struct Request: Equatable {
        let id: String
        let text: String
        let agentName: String?
    }

    /// Whether a reply is being listened to. Published only when that flips, so the composer
    /// slot (`ChatListenComposerSwap`) swaps without re-evaluating the pane on every tick.
    final class Activity: ObservableObject {
        @Published fileprivate(set) var isActive = false
    }
    let activity = Activity()

    @Published private(set) var state: State = .idle {
        didSet {
            let active = state != .idle
            if activity.isActive != active { activity.isActive = active }
        }
    }
    @Published private(set) var activeMessageID: String?
    @Published private(set) var activeAgentName: String?
    @Published private(set) var progress: Double = 0
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var durationSeconds: TimeInterval = 0
    @Published private(set) var usingDeviceVoice: Bool = false

    @Published var speed: Double {
        didSet {
            let resolved = ReplySpeechSpeed.resolved(speed)
            if abs(resolved - speed) > 0.001 {
                speed = resolved
                return
            }
            defaults.set(resolved, forKey: ReplySpeechSettingsKeys.speed)
            applySpeedToActivePlayer()
        }
    }

    @Published var voiceID: String {
        didSet {
            let resolved = ReplySpeechVoice.resolvedVoiceID(voiceID)
            if resolved != voiceID {
                voiceID = resolved
                return
            }
            defaults.set(resolved, forKey: ReplySpeechSettingsKeys.voice)
        }
    }

    private let client: ReplySpeechClient
    private let defaults: UserDefaults
    private var cache = ReplySpeechLRUCache(capacity: 8)
    private var currentRequest: Request?
    private var prepareTask: Task<Void, Never>?
    private var generation: Int = 0

    private var audioPlayer: AVAudioPlayer?
    private var speechSynthesizer: AVSpeechSynthesizer?
    /// What the device voice is reading, and how far it is.
    private struct DeviceSpeech {
        let text: NSString
        let utterance: AVSpeechUtterance
        /// Where `utterance` begins in `text`.
        let start: Int
        /// Where the word being spoken begins in `text`.
        var word: Int
    }
    private var deviceSpeech: DeviceSpeech?
    private var progressTimer: Timer?
    private var ownsAudioSession = false
    private var pauseInfo: (source: ReplyListenPauseSource, pausedAt: TimeInterval)?
    private var remotePauseExpiryTask: Task<Void, Never>?

    private let delegateBridge = DelegateBridge()
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var remoteCommandTokens: [Any] = []

    /// Seconds on a clock that keeps counting while the phone sleeps. `systemUptime` stops
    /// then, so a reply paused from the lock screen stayed resumable for hours and a car's
    /// Play could start it (#1390).
    private static func now() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }

    private var currentPhase: ReplyListenPhase {
        switch state {
        case .idle:
            return .idle
        case .preparing:
            return .preparing
        case .playing:
            return .playing
        case .paused:
            let info = pauseInfo ?? (source: .inApp, pausedAt: Self.now())
            return .paused(source: info.source, pausedAt: info.pausedAt)
        case .needsSetup:
            return .needsSetup
        case .failed:
            return .failed
        }
    }

    #if DEBUG
    private var fixtureFailedOnce = false
    private static var fixtureMode: String? {
        let raw = UITestConfig.environment["HERDR_LISTEN_FIXTURE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw, !raw.isEmpty, raw != "0" else { return nil }
        return raw
    }
    #endif

    init(
        client: ReplySpeechClient = ReplySpeechClient(),
        defaults: UserDefaults = .standard,
        speechSynthesizer: AVSpeechSynthesizer? = nil
    ) {
        self.client = client
        self.defaults = defaults
        self.speechSynthesizer = speechSynthesizer
        let storedSpeed = defaults.object(forKey: ReplySpeechSettingsKeys.speed) as? Double
        self.speed = ReplySpeechSpeed.resolved(storedSpeed ?? ReplySpeechSpeed.defaultRate)
        self.voiceID = ReplySpeechVoice.resolvedVoiceID(defaults.string(forKey: ReplySpeechSettingsKeys.voice))

        delegateBridge.onAudioFinished = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePlaybackFinished()
            }
        }
        delegateBridge.onAudioDecodeError = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleAudioDecodeError()
            }
        }
        delegateBridge.onSpeechProgress = { [weak self] utterance, range in
            Task { @MainActor [weak self] in
                self?.handleSpeechProgress(utterance, range: range)
            }
        }
        delegateBridge.onSpeechFinished = { [weak self] utterance in
            Task { @MainActor [weak self] in
                guard let self, utterance === self.deviceSpeech?.utterance else { return }
                self.handlePlaybackFinished()
            }
        }

        installAudioNotifications()
    }

    // MARK: - Public Controls

    func listen(id: String, text: String, agentName: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Playback takes the audio session from the microphone and covers the button that stops
        // the dictation.
        guard !SpeechDictator.activity.isBusy else { return }

        // Starting a new Listen always stops the current one cleanly.
        stopPlaybackOnly(deactivateSession: false)
        prepareTask?.cancel()
        prepareTask = nil

        generation &+= 1
        let attempt = generation
        let request = Request(id: id, text: trimmed, agentName: agentName)
        currentRequest = request
        activeMessageID = id
        activeAgentName = agentName
        progress = 0
        elapsedSeconds = 0
        durationSeconds = 0
        usingDeviceVoice = false

        #if DEBUG
        if let mode = Self.fixtureMode {
            runFixture(mode: mode, attempt: attempt)
            return
        }
        #endif

        let apiKey: String?
        do {
            apiKey = try VoicePreferencesStore.shared.loadAPIKey()
        } catch {
            deactivatePlaybackSessionIfOwned()
            state = .failed("Couldn't read your OpenRouter API key from Keychain.")
            syncRemoteControls()
            return
        }

        let key: String
        switch ReplyListenPolicy.startAction(apiKey: apiKey) {
        case .needsOpenRouterSetup:
            deactivatePlaybackSessionIfOwned()
            state = .needsSetup
            syncRemoteControls()
            return
        case .synthesizeWithOpenRouter(let trimmedKey):
            key = trimmedKey
        }

        let selectedVoice = ReplySpeechVoice.resolvedVoiceID(
            defaults.string(forKey: ReplySpeechSettingsKeys.voice) ?? voiceID
        )
        let cacheKey = ReplySpeechCacheKey(messageID: id, text: trimmed, voice: selectedVoice)
        if let cached = cache.get(cacheKey) {
            playAudioData(cached.audioData)
            return
        }

        state = .preparing
        prepareTask = Task { [weak self] in
            guard let self else { return }
            do {
                let script = try await self.client.rewriteScript(reply: trimmed, apiKey: key)
                try Task.checkCancellation()
                let audioData = try await self.client.synthesizeSpeech(
                    script: script,
                    voice: selectedVoice,
                    apiKey: key
                )
                try Task.checkCancellation()
                guard self.generation == attempt else { return }
                self.cache.insert(ReplySpeechCacheEntry(script: script, audioData: audioData), for: cacheKey)
                self.playAudioData(audioData)
            } catch is CancellationError {
                return
            } catch let speechError as ReplySpeechError {
                guard self.generation == attempt else { return }
                if speechError == .cancelled { return }
                self.deactivatePlaybackSessionIfOwned()
                self.state = .failed(speechError.userMessage)
                self.syncRemoteControls()
            } catch {
                guard self.generation == attempt else { return }
                self.deactivatePlaybackSessionIfOwned()
                self.state = .failed("Couldn't prepare audio. Try again or use device voice.")
                self.syncRemoteControls()
            }
        }
    }

    func pause(source: ReplyListenPauseSource = .inApp) {
        guard state == .playing else { return }
        if let player = audioPlayer {
            player.pause()
            elapsedSeconds = player.currentTime
            if player.duration > 0 {
                progress = min(1, max(0, player.currentTime / player.duration))
            }
        } else if let synth = speechSynthesizer, synth.isSpeaking {
            // At once, not at the word's end: `syncRemoteControls` below releases the audio
            // session, which must not happen while the voice is still speaking (#1392).
            synth.pauseSpeaking(at: .immediate)
        }
        stopProgressTimer()
        pauseInfo = (source: source, pausedAt: Self.now())
        state = .paused
        syncRemoteControls()
    }

    func resume() {
        guard state == .paused else { return }
        pauseInfo = nil
        remotePauseExpiryTask?.cancel()
        remotePauseExpiryTask = nil
        activatePlaybackSession()
        if let player = audioPlayer {
            player.enableRate = true
            player.rate = Float(speed)
            player.play()
            startProgressTimer()
            state = .playing
            syncRemoteControls()
        } else if let synth = speechSynthesizer, synth.isPaused || synth.isSpeaking {
            // `isSpeaking` too: a quick Play can come before the pause is reported, and
            // stopping then would lose the place in the reply.
            if !speakRestAtNewSpeed() { synth.continueSpeaking() }
            state = .playing
            syncRemoteControls()
        } else {
            stop()
        }
    }

    func togglePlayPause() {
        switch state {
        case .playing: pause(source: .inApp)
        case .paused: resume()
        default: break
        }
    }

    /// Called when the user navigates away from a chat view (e.g. back to the agent list or
    /// into Terminal mode). Cancels in-flight preparation and tears down any paused/failed
    /// session so audio cannot burst out or be resumed by Bluetooth/AirPods while off-chat.
    func handleChatHidden() {
        guard ReplyListenPolicy.shouldStopWhenChatHidden(phase: currentPhase) else { return }
        stop()
    }

    func cycleSpeed() {
        speed = ReplySpeechSpeed.next(after: speed)
    }

    func stop() {
        generation &+= 1
        prepareTask?.cancel()
        prepareTask = nil
        stopPlaybackOnly(deactivateSession: true)
        currentRequest = nil
        activeMessageID = nil
        activeAgentName = nil
        progress = 0
        elapsedSeconds = 0
        durationSeconds = 0
        usingDeviceVoice = false
        state = .idle
    }

    /// Stops playback immediately when dictation starts without deactivating `AVAudioSession`,
    /// so we never race or tear down dictation's audio session.
    func stopForDictation() {
        guard state != .idle else { return }
        generation &+= 1
        prepareTask?.cancel()
        prepareTask = nil
        ownsAudioSession = false
        stopPlaybackOnly(deactivateSession: false)
        currentRequest = nil
        activeMessageID = nil
        activeAgentName = nil
        progress = 0
        elapsedSeconds = 0
        durationSeconds = 0
        usingDeviceVoice = false
        state = .idle
    }

    func retry() {
        guard let request = currentRequest else { return }
        listen(id: request.id, text: request.text, agentName: request.agentName)
    }

    func useDeviceVoice() {
        guard let request = currentRequest else { return }
        generation &+= 1
        prepareTask?.cancel()
        prepareTask = nil
        stopPlaybackOnly(deactivateSession: false)
        #if DEBUG
        if Self.fixtureMode != nil {
            let wav = Self.makeFixtureWAV(durationSeconds: 30.0)
            playAudioData(wav, usingDeviceVoice: true)
            return
        }
        #endif
        startDeviceVoice(text: request.text)
    }

    // MARK: - Playback Engines

    private func playAudioData(_ data: Data, usingDeviceVoice: Bool = false) {
        stopPlaybackOnly(deactivateSession: false)
        activatePlaybackSession()
        do {
            // Kokoro glues several MP3 segments together; without this the player reports the
            // first segment's length (2 s for a 40 s reply) and clamps the elapsed time to it.
            let player = try AVAudioPlayer(data: MP3StreamHeader.normalizedForPlayback(data))
            player.delegate = delegateBridge
            player.enableRate = true
            player.rate = Float(speed)
            guard player.prepareToPlay(), player.play() else {
                deactivatePlaybackSessionIfOwned()
                state = .failed("Couldn't start audio playback.")
                return
            }
            audioPlayer = player
            self.usingDeviceVoice = usingDeviceVoice
            durationSeconds = max(0, player.duration)
            elapsedSeconds = 0
            progress = 0
            pauseInfo = nil
            state = .playing
            syncRemoteControls()
            startProgressTimer()
        } catch {
            deactivatePlaybackSessionIfOwned()
            state = .failed("Couldn't decode audio. Try again or use device voice.")
            syncRemoteControls()
        }
    }

    private func startDeviceVoice(text: String) {
        let spoken = ReplySpeechPlainText.spoken(fromMarkdown: text)
        guard !spoken.isEmpty else {
            deactivatePlaybackSessionIfOwned()
            state = .failed(ReplySpeechError.emptyInput.userMessage)
            syncRemoteControls()
            return
        }
        stopPlaybackOnly(deactivateSession: false)
        activatePlaybackSession()

        let synthesizer = speechSynthesizer ?? AVSpeechSynthesizer()
        synthesizer.delegate = delegateBridge
        speechSynthesizer = synthesizer

        usingDeviceVoice = true
        durationSeconds = 0
        elapsedSeconds = 0
        progress = 0
        pauseInfo = nil
        state = .playing
        syncRemoteControls()
        speak(spoken as NSString, from: 0, with: synthesizer)
    }

    private func speak(_ text: NSString, from start: Int, with synthesizer: AVSpeechSynthesizer) {
        let utterance = AVSpeechUtterance(string: text.substring(from: start))
        utterance.rate = deviceSpeechRate(for: speed)
        deviceSpeech = DeviceSpeech(text: text, utterance: utterance, start: start, word: start)
        synthesizer.speak(utterance)
    }

    /// An utterance keeps the rate it was queued with, so a new speed reads the rest of the
    /// reply, from the word being spoken, as a new one. False when the rate is the same.
    private func speakRestAtNewSpeed() -> Bool {
        guard let synthesizer = speechSynthesizer, let speech = deviceSpeech,
              speech.utterance.rate != deviceSpeechRate(for: speed) else { return false }
        synthesizer.stopSpeaking(at: .immediate)
        speak(speech.text, from: speech.word, with: synthesizer)
        return true
    }

    private func deviceSpeechRate(for multiplier: Double) -> Float {
        let base = AVSpeechUtteranceDefaultSpeechRate
        let factor: Float
        if multiplier >= 1.45 {
            factor = 1.24
        } else if multiplier >= 1.2 {
            factor = 1.12
        } else {
            factor = 1.0
        }
        return min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, base * factor))
    }

    private func applySpeedToActivePlayer() {
        if let player = audioPlayer {
            player.enableRate = true
            player.rate = Float(speed)
            updateNowPlayingInfo()
        } else if state == .playing, speakRestAtNewSpeed() {
            updateNowPlayingInfo()
        }
    }

    private func stopPlaybackOnly(deactivateSession: Bool) {
        stopProgressTimer()
        pauseInfo = nil
        remotePauseExpiryTask?.cancel()
        remotePauseExpiryTask = nil
        if let player = audioPlayer {
            player.delegate = nil
            player.stop()
            audioPlayer = nil
        }
        if let synth = speechSynthesizer {
            synth.stopSpeaking(at: .immediate)
        }
        deviceSpeech = nil
        removeRemoteCommands()
        clearNowPlayingInfo()
        if deactivateSession {
            deactivatePlaybackSessionIfOwned()
        }
    }

    private func handlePlaybackFinished() {
        guard state == .playing || state == .paused else { return }
        stop()
    }

    private func handleAudioDecodeError() {
        guard state == .playing || state == .paused else { return }
        stopPlaybackOnly(deactivateSession: true)
        state = .failed("Audio playback interrupted. Try again or use device voice.")
    }

    private func handleSpeechProgress(_ utterance: AVSpeechUtterance, range: NSRange) {
        guard let speech = deviceSpeech, utterance === speech.utterance else { return }
        deviceSpeech?.word = speech.start + range.location
        progress = Double(speech.start + NSMaxRange(range)) / Double(speech.text.length)
    }

    // MARK: - Progress Timer

    private func startProgressTimer() {
        stopProgressTimer()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickProgress()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func tickProgress() {
        guard state == .playing, let player = audioPlayer else { return }
        elapsedSeconds = max(0, player.currentTime)
        durationSeconds = max(0, player.duration)
        if durationSeconds > 0 {
            progress = min(1, max(0, elapsedSeconds / durationSeconds))
        }
        updateNowPlayingInfo()
    }

    // MARK: - Audio Session & Interruptions

    private func activatePlaybackSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true)
            ownsAudioSession = true
        } catch {
            // Keep going best-effort if the simulator/host declines category activation.
        }
    }

    private func deactivatePlaybackSessionIfOwned() {
        guard ownsAudioSession else { return }
        ownsAudioSession = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func installAudioNotifications() {
        let center = NotificationCenter.default
        interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                if type == .began, self.state == .playing {
                    self.pause(source: .systemInterruption)
                }
            }
        }

        routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let reasonRaw,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
                if reason == .oldDeviceUnavailable, self.state == .playing {
                    self.pause(source: .systemInterruption)
                }
            }
        }
    }

    // MARK: - Lock Screen / Now Playing

    private func syncRemoteControls() {
        let now = Self.now()
        let phase = currentPhase
        let commandState = ReplyListenPolicy.remoteCommandState(for: phase, now: now)

        remotePauseExpiryTask?.cancel()
        remotePauseExpiryTask = nil

        if commandState.registered {
            installRemoteCommandTargetsIfNeeded()
            let center = MPRemoteCommandCenter.shared()
            center.playCommand.isEnabled = commandState.playEnabled
            center.pauseCommand.isEnabled = commandState.pauseEnabled
            center.togglePlayPauseCommand.isEnabled = commandState.togglePlayPauseEnabled
            center.stopCommand.isEnabled = commandState.stopEnabled
            if ReplyListenPolicy.shouldPublishNowPlaying(for: phase, now: now) {
                updateNowPlayingInfo()
            }
            if case .paused(let source, let pausedAt) = phase, source == .remote {
                let remaining = max(0, (pausedAt + ReplyListenPolicy.remotePauseTimeout) - now)
                remotePauseExpiryTask = Task { [weak self] in
                    let nanos = UInt64(remaining * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: nanos)
                    guard !Task.isCancelled else { return }
                    self?.expireRemotePauseIfNeeded()
                }
            }
        } else {
            removeRemoteCommands()
            clearNowPlayingInfo()
            if !ReplyListenPolicy.shouldHoldAudioSession(for: phase, now: now) {
                deactivatePlaybackSessionIfOwned()
            }
        }
    }

    private func expireRemotePauseIfNeeded() {
        let now = Self.now()
        guard case .paused = currentPhase,
              !ReplyListenPolicy.remoteCommandState(for: currentPhase, now: now).registered else {
            return
        }
        syncRemoteControls()
    }

    private func updateNowPlayingInfo() {
        let now = Self.now()
        guard ReplyListenPolicy.shouldPublishNowPlaying(for: currentPhase, now: now) else {
            clearNowPlayingInfo()
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: "Agent reply",
            MPMediaItemPropertyArtist: activeAgentName ?? "HerdrUp",
            MPNowPlayingInfoPropertyPlaybackRate: state == .playing ? speed : 0.0,
        ]
        if durationSeconds > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = durationSeconds
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsedSeconds
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func clearNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func handleRemoteCommand(_ command: ReplyListenRemoteCommand) -> MPRemoteCommandHandlerStatus {
        let now = Self.now()
        switch ReplyListenPolicy.handleRemoteCommand(command, phase: currentPhase, now: now) {
        case .resume:
            resume()
            return .success
        case .pause:
            pause(source: .remote)
            return .success
        case .stop:
            stop()
            return .success
        case .reject(let cleanupStaleSession):
            if cleanupStaleSession {
                stop()
            } else {
                syncRemoteControls()
            }
            return .noActionableNowPlayingItem
        }
    }

    nonisolated private static func dispatchRemoteCommand(
        _ listener: ReplyListener?,
        command: ReplyListenRemoteCommand
    ) -> MPRemoteCommandHandlerStatus {
        guard let listener else { return .noActionableNowPlayingItem }
        if Thread.isMainThread {
            return MainActor.assumeIsolated { listener.handleRemoteCommand(command) }
        }
        Task { @MainActor [weak listener] in
            _ = listener?.handleRemoteCommand(command)
        }
        return .noActionableNowPlayingItem
    }

    private func installRemoteCommandTargetsIfNeeded() {
        guard remoteCommandTokens.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()

        remoteCommandTokens = [
            center.playCommand.addTarget { [weak self] _ in
                Self.dispatchRemoteCommand(self, command: .play)
            },
            center.pauseCommand.addTarget { [weak self] _ in
                Self.dispatchRemoteCommand(self, command: .pause)
            },
            center.togglePlayPauseCommand.addTarget { [weak self] _ in
                Self.dispatchRemoteCommand(self, command: .togglePlayPause)
            },
            center.stopCommand.addTarget { [weak self] _ in
                Self.dispatchRemoteCommand(self, command: .stop)
            },
        ]
    }

    private func removeRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        let commands = [
            center.playCommand,
            center.pauseCommand,
            center.togglePlayPauseCommand,
            center.stopCommand,
        ]
        if !remoteCommandTokens.isEmpty {
            for (command, token) in zip(commands, remoteCommandTokens) {
                command.removeTarget(token)
            }
            remoteCommandTokens.removeAll()
        }
        for command in commands {
            command.isEnabled = false
        }
    }

    // MARK: - DEBUG Fixture

    #if DEBUG
    private func runFixture(mode: String, attempt: Int) {
        if mode == "no-key" {
            deactivatePlaybackSessionIfOwned()
            state = .needsSetup
            syncRemoteControls()
            return
        }
        state = .preparing
        prepareTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
            } catch {
                return
            }
            guard let self, self.generation == attempt else { return }
            if mode == "fail", !self.fixtureFailedOnce {
                self.fixtureFailedOnce = true
                self.state = .failed("OpenRouter error (503): Simulated listen failure.")
                return
            }
            // Long enough that slow UI-test queries never outlast playback.
            let wav = Self.makeFixtureWAV(durationSeconds: 30.0)
            self.playAudioData(wav)
        }
    }

    private static func makeFixtureWAV(durationSeconds: Double) -> Data {
        let rate = VoiceWAVEncoder.sampleRate
        let sampleCount = max(1, Int(Double(rate) * durationSeconds))
        var samples = [Int16](repeating: 0, count: sampleCount)
        let freq = 440.0
        let amplitude = 1_200.0
        for i in 0..<sampleCount {
            let t = Double(i) / Double(rate)
            samples[i] = Int16(sin(2.0 * Double.pi * freq * t) * amplitude)
        }
        return VoiceWAVEncoder.encodePCM16LE(samples, sampleRate: rate)
    }
    #endif

    // MARK: - Delegate Bridge

    private final class DelegateBridge: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
        var onAudioFinished: ((Bool) -> Void)?
        var onAudioDecodeError: (() -> Void)?
        var onSpeechProgress: ((AVSpeechUtterance, NSRange) -> Void)?
        var onSpeechFinished: ((AVSpeechUtterance) -> Void)?

        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            onAudioFinished?(flag)
        }

        func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
            onAudioDecodeError?()
        }

        func speechSynthesizer(
            _ synthesizer: AVSpeechSynthesizer,
            willSpeakRangeOfSpeechString characterRange: NSRange,
            utterance: AVSpeechUtterance
        ) {
            onSpeechProgress?(utterance, characterRange)
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            onSpeechFinished?(utterance)
        }
    }
}
