import Accelerate
import AVFoundation
import HerdrKit
import Speech
import SwiftUI

/// Voice dictation for a text field.
///
/// Tap the mic to start, speak, tap again to stop. A pause does not end it.
///
/// Supports two engines configured in Settings › Voice (zero downloaded models):
/// 1. **On-device** (default): `SFSpeechRecognizer` with `requiresOnDeviceRecognition = true`
///    and live `contextualStrings` (active agent/topic + personal dictionary). Audio never leaves
///    the phone.
/// 2. **OpenRouter (BYOK)**: records 16 kHz mono WAV in memory via the same `AVAudioEngine` tap
///    (driving the same `VoiceLevelRelay` waveform/glow) and sends it to OpenRouter on stop using
///    the user's Keychain-stored API key for single-shot context-aware transcription & cleanup.
///    Optional on-device captions use the same tap. They never enter a command or draft by
///    themselves, and a speech recognition failure cannot stop the recording.
@MainActor
final class SpeechDictator: ObservableObject {
    typealias State = SpeechDictationState

    /// Whether any dictation is running, wherever it started: Listen is off meanwhile. Published
    /// apart from the dictators, so a reply's Listen button does not follow every word.
    final class Activity: ObservableObject {
        @Published fileprivate var busyDictators = 0
        var isBusy: Bool { busyDictators > 0 }
    }
    static let activity = Activity()

    @Published private(set) var state: State = .idle {
        didSet {
            let wasBusy = Self.isBusy(oldValue)
            if wasBusy != isBusy { Self.activity.busyDictators += wasBusy ? -1 : 1 }
        }
    }
    /// The live (on-device) or finalized (OpenRouter) transcript of the CURRENT dictation session.
    @Published private(set) var transcript: String = ""
    @Published private(set) var livePreview = ""
    var showsPreview: Bool { isBusy && !livePreview.isEmpty }
    var isCloud: Bool { activeEngine == .openRouter }
    /// A user-facing note (permission denied, unavailable, OpenRouter error), surfaced by `MicButton`.
    @Published private(set) var note: String?

    /// How a session ended: what it heard and whether that is the recognizer's settled text
    /// (every kept word final on-device, or the cloud's whole result). Only a settled transcript
    /// may send ("press enter"). Text and settledness travel together, so no reader pairs a
    /// transcript with another session's finality.
    struct Outcome: Equatable {
        /// Distinguishes two sessions that ended with the same text.
        let id: Int
        let transcript: String
        let isFinal: Bool
        /// Why the session ended unasked: a failure (`SpeechDictator.note`), or `limitNote`
        /// beside a settled transcript.
        let note: String?
    }

    /// The recording filled its two minutes (`VoiceWAVEncoder.maxDurationSeconds`): the words up
    /// to there are delivered, whatever was said after them was not recorded.
    static let limitNote: String = {
        let duration = Duration.seconds(VoiceWAVEncoder.maxDurationSeconds)
        return "Recording stopped at the limit of \(duration.formatted(.units(allowed: [.minutes, .seconds], width: .wide)))."
    }()

    /// Published once each time a session returns to idle (stopped, finished, cancelled, or
    /// failed), after `state` is already `.idle`.
    @Published private(set) var outcome: Outcome?
    private var outcomeCount = 0

    /// Chosen when local recognition starts (see `DictationLocale`), so a language the user
    /// sets up while the app is running is picked up without a relaunch.
    private var recognizer: SFSpeechRecognizer?
    private let capture = VoiceAudioCaptureSession()
    /// The local recognition request (on-device engine or cloud preview). Held in a lock-guarded box
    /// because the tap runs on an audio thread and the request is SWAPPED on every segment roll
    /// (see `rollSegment`) while the engine + tap keep running uninterrupted.
    private let box = RequestBox()
    /// Bounded 16 kHz mono PCM16 accumulator used in OpenRouter mode.
    private let pcmBuffer = VoicePCMBuffer()
    private var task: SFSpeechRecognitionTask?
    private var transcribeTask: Task<Void, Never>?
    private let recordings = DictationRecoveryStore.shared
    private(set) var recordingID: UUID?
    var unfinishedClip: DictationRecoveryStore.Clip? { recordingID.flatMap { recordings.clip($0) } }

    /// Too short for transcription. Offer an immediate export, without taking a recovery slot.
    private(set) var shortAudio: Data?

    /// A receiver that disappears before delivery leaves the result as text in Voice settings.
    func didDeliverTranscript() {
        guard let recordingID, !transcript.isEmpty else { return }
        recordings.discard(recordingID)
        self.recordingID = nil
    }
    private let routeInterrupt = RouteInterruptBox()
    private var activeEngine: VoiceEngine = .onDevice
    private var activeContext: VoiceContext = .empty
    private var activeConfiguration: VoiceConfiguration = VoiceConfiguration.resolve(
        engineRaw: nil, modelRaw: nil, dictionaryRaw: nil, hasAPIKey: false
    )
    private var activeAPIKey: String?
    /// Every recognition result of the session, per segment (one per task), folded into a
    /// transcript that never loses dictated text: not when the recognizer restarts its
    /// transcription after a pause, not at a roll, not at stop.
    private var accumulator = TranscriptAccumulator()
    /// What to do after each callback, with the cap on consecutive error-driven rolls.
    private var recovery = DictationRecovery()
    /// Rolls the recognition task over before `SFSpeechRecognizer`'s ~1-minute audio
    /// ceiling, so it never reaches the window where it would drop earlier text.
    private var rollTimer: Timer?
    /// Seconds a single recognition task runs before we roll it over to a fresh one — under
    /// Apple's ~60s ceiling with margin.
    private let segmentSeconds: TimeInterval = 50
    /// A recognition roll must not retire the audio tap, route observer or recording cap.
    /// Session identity gates callbacks; segment identity orders results within that session.
    private var generation = 0
    private var segment = 0
    /// On-device stop waits (`.transcribing`) for the recognizer to finalize what it heard, at
    /// most `finishSeconds`; whatever is still partial then is kept but not settled.
    private var finishingOnDevice = false
    /// The finish began because recognition gave up (`DictationRecovery` said stop), not Stop.
    private var finishInterrupted = false
    private var finishTimeout: Task<Void, Never>?
    private let finishSeconds: Double = 3
    /// Receives the input level (RMS of each tapped buffer) on the main actor while
    /// recording, for the composer's waveform and glow. Measured in the tap that already
    /// feeds recognition, so it costs no second audio path.
    var levelHandler: ((Float) -> Void)? {
        get { levelRelay.handler }
        set { levelRelay.handler = newValue }
    }
    private let levelRelay = VoiceLevelRelay()

    var isRecording: Bool { state == .recording }
    /// Busy from the moment the mic is tapped (permission acquisition) through recording and
    /// cloud transcription. Callers gate Send on this so a rapid Send during acquisition or
    /// transcription can't clear the field before the transcript arrives.
    var isBusy: Bool { Self.isBusy(state) }

    private static func isBusy(_ state: State) -> Bool {
        state == .recording || state == .requesting || state == .transcribing
    }

    /// Start a dictation session, requesting permissions on first use.
    func start(context: VoiceContext = .empty) {
        // Block re-entry while a start, recording, or cloud transcription is already in flight:
        // a rapid double-tap would otherwise install a SECOND tap on the input node (a crash).
        guard state != .requesting, state != .recording, state != .transcribing else { return }

        // Stop any reply audio playback before dictation configures the audio session.
        ReplyListener.shared.stopForDictation()

        let prefs = VoicePreferencesStore.shared
        let config = prefs.configuration
        activeContext = context
        activeConfiguration = config
        activeEngine = config.engine
        activeAPIKey = nil

        recordingID = nil
        shortAudio = nil
        accumulator.reset()
        pcmBuffer.reset()
        recovery = DictationRecovery()
        livePreview = ""
        transcript = ""
        note = nil
        generation &+= 1
        let attempt = generation

        #if DEBUG
        if Self.limitFixture != nil || Self.timeoutFixture {
            activeEngine = .openRouter
            state = .recording
            let audio = Self.limitFixture == nil ? Self.testAudio : [Float](repeating: 0.125, count: VoiceWAVEncoder.maxSampleCount)
            if pcmBuffer.appendFloat32(audio, sampleRate: Double(VoiceWAVEncoder.sampleRate)) {
                Task { [weak self] in self?.stopAtLimit(attempt: attempt) }
            }
            if let words = UITestConfig.environment["HERDR_DICTATION_PREVIEW"] {
                accumulator.begin(segment: segment)
                accumulator.result(words, segment: segment, isFinal: false, audio: nil)
                publishWords()
            }
            return
        }
        #endif

        if config.engine == .openRouter {
            guard recordings.hasRoom else {
                state = .unavailable
                note = "Recording storage is full. Save or delete unfinished recordings in Settings → Voice before dictating again."
                return
            }
            let loadedKey: String?
            do {
                loadedKey = try prefs.loadAPIKey()
            } catch {
                state = .unavailable
                note = "Couldn't read your OpenRouter API key from Keychain."
                return
            }
            guard let key = loadedKey, !key.isEmpty else {
                state = .unavailable
                note = OpenRouterVoiceError.missingAPIKey.userMessage
                return
            }
            activeAPIKey = key
            state = .requesting
            requestMicrophoneOnly { [weak self] granted in
                guard let self, self.state == .requesting, self.generation == attempt else { return }
                guard granted else {
                    self.activeAPIKey = nil
                    self.state = .denied
                    self.note = "To dictate, enable Microphone for herdrup in Settings."
                    return
                }
                do {
                    try self.beginOpenRouterSession(attempt: attempt)
                } catch {
                    self.teardown()
                    self.activeAPIKey = nil
                    self.state = .unavailable
                    self.note = "Couldn't start recording. Try again."
                }
            }
            return
        }

        state = .requesting
        requestPermissions { [weak self] granted in
            guard let self else { return }
            // A stop()/cancel() (or another start) may have superseded this request meanwhile.
            guard self.state == .requesting, self.generation == attempt else { return }
            guard granted else {
                self.state = .denied
                self.note = "To dictate, enable Microphone and Speech Recognition for herdrup in Settings."
                return
            }
            do {
                try self.beginOnDeviceSession()
            } catch {
                self.teardown()
                self.state = .unavailable
                self.note = "Couldn't start dictation. Try again."
            }
        }
    }

    /// Stop the current session. For on-device dictation, stops listening and waits briefly for
    /// the recognizer's final; for OpenRouter, finishes recording and uploads the buffered WAV
    /// for transcription.
    func stop() {
        switch state {
        case .requesting:
            cancel()
        case .transcribing:
            cancel()
        case .recording:
            if activeEngine == .openRouter {
                finishOpenRouterRecordingAndTranscribe()
            } else {
                beginOnDeviceFinish(interrupted: false)
            }
        case .idle, .denied, .unavailable:
            break
        }
    }

    /// Explicitly take the words on screen, not an outstanding recognition final. No upload,
    /// no interpretation as a hardware command, and no wait for the speech service to settle.
    func useLiveText() {
        guard isCloud, isRecording, !livePreview.isEmpty else { return }
        if inputInterrupted {
            finishOpenRouterRecordingAndTranscribe(interrupted: true)
            return
        }
        generation &+= 1
        finishAudio()
        pcmBuffer.reset()
        activeAPIKey = nil
        transcript = livePreview
        end(isFinal: false)
    }

    /// Stops the microphone and ends the current request, so the recognizer finalizes it; the
    /// segment callbacks settle the transcript (`completeOnDeviceFinish`), or the timeout does.
    private func beginOnDeviceFinish(interrupted: Bool) {
        rollTimer?.invalidate()
        rollTimer = nil
        capture.stopEngine()
        box.set(nil)   // ends the current request: its task delivers a final
        finishingOnDevice = true
        finishInterrupted = interrupted
        state = .transcribing
        guard !accumulator.isSettled else {
            completeOnDeviceFinish()
            return
        }
        let gen = generation
        finishTimeout = Task { [weak self, finishSeconds] in
            try? await Task.sleep(nanoseconds: UInt64(finishSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.finishingOnDevice, self.generation == gen else { return }
            self.completeOnDeviceFinish()
        }
    }

    private func completeOnDeviceFinish() {
        finishingOnDevice = false
        finishTimeout?.cancel()
        finishTimeout = nil
        generation &+= 1   // invalidate any in-flight callbacks from this session
        finishAudio()
        end(isFinal: accumulator.isComplete && !finishInterrupted)
    }

    /// The session is over: idle, then its outcome.
    private func end(isFinal: Bool, hitLimit: Bool = false) {
        state = .idle
        outcomeCount &+= 1
        outcome = Outcome(id: outcomeCount, transcript: transcript, isFinal: isFinal,
                          note: hitLimit ? Self.limitNote : note)
    }

    /// Abort recording or an in-flight cloud transcription without delivering a transcript
    /// (used when backgrounding, switching panes, or dismissing the composer).
    func cancel(discardCommand: Bool = false) {
        guard state == .recording || state == .requesting || state == .transcribing else { return }
        generation &+= 1
        finishingOnDevice = false
        finishTimeout?.cancel()
        finishTimeout = nil
        transcribeTask?.cancel()
        transcribeTask = nil
        finishAudio()
        if activeEngine == .openRouter {
            if discardCommand {
                pcmBuffer.reset()
                if let recordingID { recordings.discardCommand(recordingID) }
                recordingID = nil
            } else {
                if state == .recording { keepRecording() }
                if unfinishedClip != nil { note = recoveryNote("Dictation stopped.") }
            }
        }
        activeAPIKey = nil
        end(isFinal: false)
    }

    // MARK: - internals

    private func requestPermissions(_ completion: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { auth in
            let speechOK = auth == .authorized
            // AVAudioApplication.requestRecordPermission is the iOS 17+ replacement for
            // the deprecated AVAudioSession.requestRecordPermission.
            AVAudioApplication.requestRecordPermission { micOK in
                Task { @MainActor in completion(speechOK && micOK) }
            }
        }
    }

    private func requestMicrophoneOnly(_ completion: @escaping (Bool) -> Void) {
        AVAudioApplication.requestRecordPermission { micOK in
            Task { @MainActor in completion(micOK) }
        }
    }

    private func beginOnDeviceSession() throws {
        let choice = DictationLocale.choose()
        recognizer = choice.recognizer
        guard let recognizer else {
            state = .unavailable
            note = choice.unavailableNote
            return
        }

        // The tap runs for the WHOLE dictation and feeds whatever request is current in
        // the box; only the request + task are swapped on a segment roll, never the engine.
        let box = self.box
        let relay = levelRelay
        let outcome = try capture.start(
            // Ready the first request BEFORE the engine runs, so the very first audio buffers
            // have a request to go to (the box is otherwise nil for a beat and drops them).
            beforeStart: { self.startSegment(recognizer: recognizer) },
            tap: { buffer in
                box.append(buffer)
                relay.publish(VoiceLevelRelay.rms(of: buffer))
            }
        )
        guard outcome else {
            state = .unavailable
            note = "No microphone input is available right now."
            return
        }
        state = .recording

        scheduleRolls()
    }

    private func scheduleRolls() {
        let session = generation
        rollTimer = Timer.scheduledTimer(withTimeInterval: segmentSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == session else { return }
                self.rollSegment()
            }
        }
    }

    private func beginOpenRouterSession(attempt: Int) throws {
        let gen = attempt
        pcmBuffer.reset()
        routeInterrupt.reset()

        let pcm = self.pcmBuffer
        let relay = levelRelay
        let interruptBox = routeInterrupt
        let preview = VoicePreviewPreference.enabled ? DictationLocale.choose().recognizer : nil
        let previewBox = preview == nil ? nil : box
        // Apple stops AVAudioEngine before posting AVAudioEngineConfigurationChange on an internal
        // audio queue and warns against tearing down the engine synchronously inside the observer.
        // Record only a lock-guarded interruption flag on the posting queue and hop to @MainActor
        // for teardown; Stop also checks the flag + engine.isRunning synchronously.
        let outcome = try capture.start(
            onConfigurationChange: { [weak self] in
                interruptBox.markInterrupted(attempt: gen)
                Task { @MainActor [weak self] in
                    self?.handleOpenRouterConfigurationChange(attempt: gen)
                }
            },
            beforeStart: {
                if let preview {
                    self.recognizer = preview
                    self.startSegment(recognizer: preview)
                }
            },
            tap: { [weak self] buffer in
                let mono = SpeechDictator.extractMonoFloat32(from: buffer)
                guard !mono.isEmpty else { return }
                let sampleRate = buffer.format.sampleRate
                guard sampleRate.isFinite, sampleRate > 0 else { return }
                let hitCap = pcm.appendFloat32(mono, sampleRate: sampleRate)
                relay.publish(VoiceLevelRelay.rms(of: buffer))
                previewBox?.append(buffer)
                if hitCap {
                    Task { @MainActor [weak self] in self?.stopAtLimit(attempt: gen) }
                }
            }
        )
        guard outcome else {
            activeAPIKey = nil
            state = .unavailable
            note = "No microphone input is available right now."
            return
        }
        state = .recording
        if preview != nil { scheduleRolls() }
    }

    private func stopAtLimit(attempt: Int) {
        guard state == .recording, generation == attempt else { return }
        stop()
    }

    private func handleOpenRouterConfigurationChange(attempt: Int) {
        guard activeEngine == .openRouter, state == .recording, generation == attempt else { return }
        finishOpenRouterRecordingAndTranscribe(interrupted: true)
    }

    private func keepRecording() {
        let (samples, hitLimit) = pcmBuffer.drain()
        recordingID = recordings.keep(samples, hitLimit: hitLimit)?.id
        if recordingID == nil && !samples.isEmpty { shortAudio = VoiceWAVEncoder.encodePCM16LE(samples) }
    }

    private func recoveryNote(_ reason: String) -> String {
        guard let clip = unfinishedClip else { return reason }
        let failure = clip.hitLimit ? "\(Self.limitNote)\n\(reason)" : reason
        return failure + "\n\nRecording kept in Settings → Voice until you quit. Save audio to keep a copy."
    }

    private func failTranscription(_ reason: String) {
        note = recoveryNote(reason)
        end(isFinal: false)
    }

    private var inputInterrupted: Bool {
        #if DEBUG
        if Self.timeoutFixture || Self.limitFixture != nil { return false }
        #endif
        return routeInterrupt.isInterrupted(attempt: generation) || !capture.isRunning
    }

    private func finishOpenRouterRecordingAndTranscribe(interrupted: Bool = false) {
        let lostInput = interrupted || inputInterrupted
        finishAudio()
        keepRecording()
        let key = activeAPIKey
        activeAPIKey = nil
        guard !lostInput else { return failTranscription("Audio input changed during recording.") }
        guard let clip = unfinishedClip else {
            return failTranscription(OpenRouterVoiceError.audioTooShort.userMessage)
        }
        upload(clip, key: key, config: activeConfiguration, context: activeContext, retry: false)
    }

    /// Always a manual, text-only upload. Never restore the original hardware command,
    /// conversation context or credentials from the failed session.
    func retry(_ id: UUID) {
        guard !isBusy else { return }
        generation &+= 1
        activeEngine = .openRouter
        recordingID = id
        shortAudio = nil
        livePreview = ""
        transcript = ""
        accumulator.reset()
        note = nil
        guard let clip = unfinishedClip else { return failTranscription("Recording no longer available.") }
        let prefs = VoicePreferencesStore.shared
        do {
            #if DEBUG
            if Self.timeoutFixture {
                return upload(clip, key: nil, config: prefs.configuration, context: .empty, retry: true)
            }
            #endif
            let key = try prefs.loadAPIKey()
            upload(clip, key: key, config: prefs.configuration, context: .empty, retry: true)
        } catch {
            failTranscription("Couldn't read your OpenRouter API key from Keychain.")
        }
    }

    #if DEBUG
    nonisolated private static var timeoutFixture: Bool {
        ScreenshotMock.mode == .chatView && UITestConfig.environment["HERDR_DICTATION_TIMEOUT"] == "1"
    }
    /// `HERDR_DICTATION_LIMIT=<text>` (UI tests): every recording runs into the two-minute limit
    /// at once, and the transcription hears `<text>`.
    nonisolated private static var limitFixture: String? {
        switch ScreenshotMock.mode {
        case .chatView, .folders: return UITestConfig.environment["HERDR_DICTATION_LIMIT"]
        default: return nil
        }
    }
    private static let testAudio = [Float](repeating: 0.125, count: VoiceWAVEncoder.sampleRate)
    #endif

    private func upload(_ clip: DictationRecoveryStore.Clip, key: String?, config: VoiceConfiguration,
                        context: VoiceContext, retry: Bool) {
        guard recordings.begin(clip.id) else { return failTranscription("Recording unavailable or already uploading.") }
        let gen = generation
        state = .transcribing
        transcribeTask = Task { [weak self, recordings] in
            do {
                try Task.checkCancellation()
                let cleaned: String
                #if DEBUG
                if Self.timeoutFixture && !retry { throw OpenRouterVoiceError.timedOut }
                if let heard = Self.limitFixture {
                    cleaned = heard
                } else if Self.timeoutFixture {
                    let pcm = VoiceWAVEncoder.resampleFloat32ToPCM16(Self.testAudio, fromSampleRate: Double(VoiceWAVEncoder.sampleRate))
                    guard clip.wav == VoiceWAVEncoder.encodePCM16LE(pcm) else { throw OpenRouterVoiceError.audioTooShort }
                    cleaned = "Recovered words press enter"
                } else {
                    cleaned = try await Self.transcribe(clip.wav, key: key, config: config, context: context)
                }
                #else
                cleaned = try await Self.transcribe(clip.wav, key: key, config: config, context: context)
                #endif
                try Task.checkCancellation()
                recordings.finish(clip.id, transcript: cleaned)
                guard let self, self.state == .transcribing, self.generation == gen else { return }
                self.transcribeTask = nil
                self.transcript = cleaned
                self.end(isFinal: true, hitLimit: clip.hitLimit)
            } catch {
                recordings.finish(clip.id)
                guard let self, self.state == .transcribing, self.generation == gen else { return }
                self.transcribeTask = nil
                self.failTranscription((error as? OpenRouterVoiceError)?.userMessage ?? "Couldn't transcribe audio.")
            }
        }
    }

    private static func transcribe(_ wav: Data, key: String?, config: VoiceConfiguration,
                                   context: VoiceContext) async throws -> String {
        guard let key, !key.isEmpty else { throw OpenRouterVoiceError.missingAPIKey }
        return try await OpenRouterVoiceClient().transcribe(wavData: wav, apiKey: key,
            model: config.openRouterModel, context: context, personalDictionary: config.personalDictionary)
    }

    nonisolated private static func extractMonoFloat32(from buffer: AVAudioPCMBuffer) -> [Float] {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return [] }
        let stride = buffer.format.isInterleaved ? max(1, Int(buffer.format.channelCount)) : 1
        if let channelData = buffer.floatChannelData {
            let ptr = channelData[0]
            if stride == 1 {
                return Array(UnsafeBufferPointer(start: ptr, count: frameCount))
            }
            var out = [Float]()
            out.reserveCapacity(frameCount)
            for i in 0..<frameCount { out.append(ptr[i * stride]) }
            return out
        }
        if let int16Data = buffer.int16ChannelData {
            let ptr = int16Data[0]
            let scale: Float = 1.0 / Float(Int16.max)
            var out = [Float]()
            out.reserveCapacity(frameCount)
            for i in 0..<frameCount { out.append(Float(ptr[i * stride]) * scale) }
            return out
        }
        return []
    }

    /// Begin one recognition segment: a fresh request + task on the already-running engine.
    /// The OUTGOING task is NOT cancelled — `box.set` ends its request so it delivers a full
    /// FINAL result (the tail it was still recognising after the swap), which lands in its
    /// own segment. Cancelling would discard that final and lose the words in it.
    private func startSegment(recognizer: SFSpeechRecognizer) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.contextualStrings = VoiceVocabulary.mergedTerms(
            context: activeContext,
            personalDictionary: activeConfiguration.personalDictionary,
            limit: VoiceVocabulary.onDeviceMaxTerms
        )
        box.set(request)   // ends the previous request (it finalizes), routes audio here

        let session = generation
        segment &+= 1
        let gen = segment
        accumulator.begin(segment: gen)
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            // Read the result here, on the recognizer's queue, so only plain values hop to the
            // main actor.
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            // Where the words sit in this task's audio: lets the accumulator tell a result
            // that starts after the text shown from one that re-transcribes it.
            let audio = result.flatMap { r in
                TranscriptAccumulator.audio(
                    ofSegments: r.bestTranscription.segments.map { ($0.timestamp, $0.duration) }
                )
            }
            let failed = error != nil
            Task { @MainActor in
                guard let self, self.generation == session, self.recognizer != nil,
                      self.state == .recording || self.finishingOnDevice else { return }
                // Apply the result first: a callback can carry the last partial AND the error
                // that ended the task.
                if let text {
                    self.accumulator.result(text, segment: gen, isFinal: isFinal, audio: audio)
                }
                // A task that failed without a final keeps what it showed.
                if failed { self.accumulator.end(segment: gen) }
                self.publishWords()
                // Stopped: only waiting for finals, never listening on.
                if self.finishingOnDevice {
                    if self.accumulator.isSettled { self.completeOnDeviceFinish() }
                    return
                }
                switch self.recovery.after(
                    activeSegment: gen == self.segment, hasResult: text != nil,
                    isFinal: isFinal, failed: failed
                ) {
                case .keepListening:
                    break
                case .nextSegment:
                    // Finalized on a natural pause: keep going (a pause doesn't stop dictation).
                    self.startSegment(recognizer: recognizer)
                case .roll:
                    // Roll on error (routinely the ceiling).
                    self.rollSegment()
                case .stop:
                    if self.isCloud {
                        // Never offer a stale caption as the full recording.
                        self.stopRecognition()
                        self.livePreview = ""
                    } else {
                        self.note = "Dictation stopped. Tap the mic to start again."
                        self.beginOnDeviceFinish(interrupted: true)
                    }
                }
            }
        }
    }

    /// Roll to a fresh segment before the recognizer's ceiling. The current segment stays
    /// on screen and its task is left to FINALIZE; its final replaces its text in place.
    private func rollSegment() {
        guard state == .recording, let recognizer else { return }
        startSegment(recognizer: recognizer)   // box.set ends the rolled request -> it finalizes
    }

    private func publishWords() {
        let words = accumulator.text
        if isCloud {
            if livePreview != words { livePreview = words }
        } else if transcript != words {
            transcript = words
        }
    }

    private func stopRecognition() {
        rollTimer?.invalidate()
        rollTimer = nil
        recognizer = nil
        box.set(nil)
        task?.cancel()
        task = nil
    }

    private func finishAudio() {
        capture.teardown()
        stopRecognition()
        accumulator.finish()
        // Keep cloud captions separate even on cancellation, error and route changes.
        if !isCloud { publishWords() }
    }

    private func teardown() { finishAudio() }
}

/// A route change can invalidate the audio graph between checking the bus and
/// installing its tap. Never reuse that graph on the next attempt.
@MainActor
final class VoiceAudioCaptureSession {
    private var engine: AVAudioEngine?
    private var tappedInput: AVAudioInputNode?
    private var configObserver: NSObjectProtocol?
    private var sessionActive = false

    var isRunning: Bool { engine?.isRunning == true }

    private enum CaptureError: Error { case engineStartFailed }

    nonisolated static func installTap(on node: AVAudioNode, tap: @escaping @Sendable (AVAudioPCMBuffer) -> Void) -> Bool {
        HerdrInstallVoiceTap(node) { buffer, _ in tap(buffer) }
    }

    func start(
        onConfigurationChange: (@Sendable () -> Void)? = nil,
        beforeStart: (() -> Void)? = nil,
        tap: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws -> Bool {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true)
        sessionActive = true

        let engine = AVAudioEngine()
        guard let input = HerdrVoiceInput(engine), Self.installTap(on: input, tap: tap) else {
            teardown()
            return false
        }
        self.engine = engine
        tappedInput = input
        if let onConfigurationChange {
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { _ in onConfigurationChange() }
        }
        beforeStart?()
        guard HerdrStartVoiceEngine(engine) else {
            // The caller must also cancel any recognition task created by beforeStart.
            throw CaptureError.engineStartFailed
        }
        return true
    }

    func stopEngine() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        if let engine, let tappedInput {
            HerdrStopVoiceEngine(engine, tappedInput)
        }
        tappedInput = nil
        engine = nil
    }

    func teardown() {
        stopEngine()
        if sessionActive {
            sessionActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

/// Which language dictation listens in.
///
/// `SFSpeechRecognizer()` uses the region format locale alone. That is often not a
/// language the phone can transcribe on-device: an English phone set to an Italian
/// region is "en_IT", and an on-device model exists only for the languages whose
/// Dictation assets are installed. Try, in order, the region locale, the preferred
/// languages, then the keyboards in use, mapping each to a locale the recognizer
/// supports. Take the first that is available and can run on-device. We never fall back
/// to Apple's servers: the permission copy promises speech stays on the phone.
enum DictationLocale {
    struct Choice {
        let recognizer: SFSpeechRecognizer?
        let unavailableNote: String
    }

    @MainActor
    static func choose() -> Choice {
        let supported = SFSpeechRecognizer.supportedLocales()
        var tried = Set<String>()
        var languages: [String] = []
        var installedButBusy = false
        for candidate in candidates() {
            for locale in ranked(candidate, in: supported) where tried.insert(locale.identifier).inserted {
                guard let recognizer = SFSpeechRecognizer(locale: locale),
                      recognizer.supportsOnDeviceRecognition else { continue }
                if recognizer.isAvailable { return Choice(recognizer: recognizer, unavailableNote: "") }
                installedButBusy = true
            }
            if let code = candidate.language.languageCode?.identifier, !languages.contains(code) {
                languages.append(code)
            }
        }
        if installedButBusy {
            return Choice(recognizer: nil, unavailableNote: "Dictation isn't available right now.")
        }
        let names = languages.prefix(2).compactMap { Locale.current.localizedString(forLanguageCode: $0) }
        let language = names.isEmpty ? "your language" : names.joined(separator: " or ")
        return Choice(
            recognizer: nil,
            unavailableNote: "On-device dictation isn't set up for \(language). Turn on Dictation in "
                + "Settings › General › Keyboard, let the language download, then try again.")
    }

    /// Locales to try, most specific first, without duplicates.
    @MainActor
    static func candidates() -> [Locale] {
        var identifiers = [Locale.current.identifier]
        identifiers += Locale.preferredLanguages
        identifiers += UITextInputMode.activeInputModes.compactMap(\.primaryLanguage)
        var seen = Set<String>()
        return identifiers
            .filter { $0 != "dictation" && $0 != "emoji" }
            .compactMap { seen.insert($0).inserted ? Locale(identifier: $0) : nil }
    }

    /// Every supported locale in `wanted`'s language, best first: the same region, then
    /// the phone's own region, then the rest in a stable order. Only some of these have
    /// an on-device model, so the caller tries them in turn.
    static func ranked(_ wanted: Locale, in supported: Set<Locale>) -> [Locale] {
        guard let language = wanted.language.languageCode?.identifier else { return [] }
        func region(_ locale: Locale) -> String? { locale.region?.identifier }
        func rank(_ locale: Locale) -> Int {
            if region(locale) == region(wanted) { return 0 }
            if region(locale) == region(Locale.current) { return 1 }
            return 2
        }
        return supported
            .filter { $0.language.languageCode?.identifier == language }
            .sorted { (rank($0), $0.identifier) < (rank($1), $1.identifier) }
    }
}

/// Thread-safe holder for the current recognition request. The audio tap (an audio thread)
/// appends buffers through this while the main actor SWAPS the request on each segment roll.
/// A single `NSLock` around one reference is enough — append and set never contend for long.
private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    /// Install a new request (or nil to clear); ends the one it replaces so its recognizer
    /// finalizes rather than leaking the audio pipeline.
    func set(_ r: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock(); let old = request; request = r; lock.unlock()
        old?.endAudio()
    }
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); let r = request; lock.unlock()
        r?.append(buffer)
    }
}

/// Thread-safe interruption latch shared between AVAudioEngine's notification posting queue
/// and the main-actor Stop path so route changes never tear down audio inside the observer.
private final class RouteInterruptBox: @unchecked Sendable {
    private let lock = NSLock()
    private var interruptedAttempt: Int?

    func reset() {
        lock.lock()
        interruptedAttempt = nil
        lock.unlock()
    }

    func markInterrupted(attempt: Int) {
        lock.lock()
        interruptedAttempt = attempt
        lock.unlock()
    }

    func isInterrupted(attempt: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return interruptedAttempt == attempt
    }
}

/// A mic button that dictates into a bound text field. The recognized text is APPENDED
/// to whatever is already in the field (captured when recording starts), so dictation
/// never erases what the user typed. Idle shows a mic; recording shows a red stop icon.
/// Recording auto-stops when the app backgrounds, when the enclosing surface goes
/// inactive (a keep-mounted terminal pane that is no longer front — so the mic is never
/// hot behind a hidden pane), or when the button leaves the hierarchy.
struct MicButton: View {
    @Binding var text: String
    /// Idle tint (matches the sibling composer/reply glyphs at each site).
    var tint: Color = Palette.textDim
    /// False when the enclosing surface is backgrounded (e.g. a keep-mounted terminal
    /// pane that is no longer front): recording auto-stops so the mic never runs hidden.
    var isActive: Bool = true
    /// True when a local modal sheet or panel covers this composer. Blocks DJI Mic hardware
    /// button registration without cancelling touch-started dictation (unlike `isActive`).
    var isHardwareCovered: Bool = false
    /// Mirrors the live recording state out to the parent (used to disable the field
    /// while dictating and to suppress the terminal's ctrl-chord interception).
    var recording: Binding<Bool>?
    /// Read-only composer context (active agent/topic, board names) injected into both
    /// on-device `contextualStrings` and OpenRouter transcription prompts.
    var context: VoiceContext = .empty
    /// Called when a dictation session begins — e.g. to disarm a pending ctrl chord.
    var onStart: () -> Void = {}
    /// Sends the composer: called with the composed text when a hardware-started dictation ends
    /// with "press enter". Nil where the composer cannot send that way; the phrase is then just
    /// dropped from the text.
    var onVoiceSubmit: ((String) -> Void)? = nil
    /// What a hardware-started dictation may do (`VoiceCommandDecider`): `.owner` runs "open"/
    /// "tell" against this host's agents (`VoiceCommandCenter`); `.guest` (someone else's share)
    /// keeps speech as this composer's own text.
    var voicePolicy: VoiceCommandPolicy = .owner

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.chatCoveredAbove) private var chatCoveredAbove
    /// The enclosing composer's level meter, when there is one; it drives the waveform
    /// and the glowing border.
    @Environment(VoiceLevelMeter.self) private var meter: VoiceLevelMeter?
    @StateObject private var dictator = SpeechDictator()
    /// The field's content when recording started; the transcript is appended after it.
    @State private var base: String = ""
    @State private var alertNote: String?
    @State private var exportDocument: DictationAudioDocument?
    /// Stable registration token for hardware button toggles (`DJIMicController`).
    @State private var djiMicTargetID = UUID()
    /// Tracks whether the active dictation session was started by DJI Mic hardware so
    /// BLE link loss stops hardware-started sessions without interrupting touch dictation.
    @State private var startedByHardware = false
    /// The session was started by the DJI Mic and has not been cancelled or taken over by a tap:
    /// its transcript is checked for voice commands when it ends, in the scope it started in.
    /// Unlike `startedByHardware`, it survives the stop edge, which is exactly when the command
    /// is read.
    @State private var hardwareCommandSession: VoiceCapture?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isModalCovered: Bool {
        DJIMicTogglePolicy.isModalCovered(
            isHardwareCovered: isHardwareCovered,
            chatCoveredAbove: chatCoveredAbove,
            isShowingDictationAlert: alertNote != nil
        )
    }

    /// Whether this composer should remain registered with `DJIMicController`.
    /// Active dictation (`.requesting` or `.recording`) stays registered behind a modal cover so
    /// transmitter Stop and `.hardwareLinkLost` still reach it, then unregisters once inactive.
    private var shouldRegisterHardwareTarget: Bool {
        DJIMicTogglePolicy.shouldRegisterHardwareTarget(
            isPaneActive: isActive,
            isSceneActive: scenePhase == .active,
            isCoveredByModal: isModalCovered,
            dictationState: dictator.state
        )
    }

    private struct HardwareTarget: Equatable {
        let registered: Bool
        let covered: Bool
        let enabled: Bool
        let context: VoiceContext
    }

    private var hardwareTarget: HardwareTarget {
        HardwareTarget(registered: shouldRegisterHardwareTarget, covered: isModalCovered,
                       enabled: isEnabled, context: context)
    }

    var body: some View {
        Button {
            if dictator.isRecording {
                startedByHardware = false
                hardwareCommandSession = nil
                dictator.stop()
            } else if dictator.state == .transcribing || dictator.state == .requesting {
                startedByHardware = false
                hardwareCommandSession = nil
                dictator.cancel()
            } else {
                startDictation(startedByHardware: false)
            }
        } label: {
            ZStack {
                if dictator.state == .requesting || dictator.state == .transcribing {
                    Spinner().foregroundStyle(Palette.textDim)
                        .frame(width: 44, height: 44)
                        .transition(AppMotion.opacityTransition)
                } else if dictator.isRecording {
                    ComposerActionIcon(
                        image: Image(systemName: "stop.circle.fill"),
                        tint: Palette.brand
                    )
                    .transition(AppMotion.iconSwapTransition(reduceMotion: reduceMotion))
                } else {
                    ComposerActionIcon(
                        image: Image("ComposerMic"),
                        tint: tint
                    )
                    .transition(AppMotion.iconSwapTransition(reduceMotion: reduceMotion))
                }
            }
            .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: dictator.state)
        }
        .buttonStyle(ComposerIconButtonStyle())
        .accessibilityLabel(
            dictator.isRecording ? "Stop dictation"
                : dictator.state == .transcribing ? "Cancel transcription"
                : "Dictate"
        )
        .accessibilityIdentifier("composer-dictation")
        .background { if dictator.isRecording { VoiceRipples() } }
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: dictator.isRecording)
        // Live-append the transcript to the bound field as partial (or final cloud) results arrive.
        .onChange(of: dictator.transcript) { _, t in
            guard !t.isEmpty else { return }
            let result = compose(t)
            if text != result { text = result }
        }
        // Mirror BUSY (requesting, recording, or transcribing), so the parent gates Send from the
        // moment the mic is tapped until transcription finishes.
        .onChange(of: dictator.state) { _, state in
            if let recording, recording.wrappedValue != dictator.isBusy { recording.wrappedValue = dictator.isBusy }
            if state == .recording { meter?.begin() } else { meter?.end() }
            if state != .recording && state != .requesting {
                startedByHardware = false
            }
            if state == .denied || state == .unavailable { hardwareCommandSession = nil }
        }
        // Only mounting/unmounting the caption affects the enclosing composer. Its own
        // observation handles word changes without writing partial text into the draft.
        .onChange(of: dictator.showsPreview) { _, visible in
            meter?.liveDictation = visible ? dictator : nil
        }
        // A hardware-started session decides what it heard once it ends.
        .onChange(of: dictator.outcome) { _, outcome in
            guard let outcome else { return }
            if outcome.isFinal { dictator.didDeliverTranscript() }
            let capture = hardwareCommandSession
            hardwareCommandSession = nil
            // A settled transcript is read for commands also when the recording hit its limit.
            guard let capture, outcome.isFinal || (outcome.note == nil && !dictator.isCloud) else {
                if isActive { alertNote = outcome.note }
                return
            }
            applyVoiceCommand(capture, outcome)
        }
        // A single transition per SwiftUI update, including when both the scene and the
        // pane leave together. Updating a registered handler must not reorder the targets.
        .onChange(of: hardwareTarget) { old, new in
            if new.registered && !old.registered {
                syncDJIMicTarget()
            } else if new.registered {
                updateDJIMicTargetHandler()
            } else if old.registered {
                DJIMicController.shared.unregisterTarget(id: djiMicTargetID)
            }
        }
        .onAppear { syncDJIMicTarget() }
        .onChange(of: DJIMicTogglePolicy.shouldCancelDictation(isPaneActive: isActive, isSceneActive: scenePhase == .active)) { _, cancel in
            guard cancel, dictator.isBusy else { return }
            startedByHardware = false
            hardwareCommandSession = nil
            dictator.cancel()
        }
        .onDisappear {
            startedByHardware = false
            hardwareCommandSession = nil
            dictator.cancel()
            if meter?.liveDictation === dictator { meter?.liveDictation = nil }
            DJIMicController.shared.unregisterTarget(id: djiMicTargetID)
        }
        // A failed start has no outcome. Listen for each attempt, even two identical errors.
        .onReceive(dictator.$note) { note in
            if isActive, dictator.state == .denied || dictator.state == .unavailable { alertNote = note }
        }
        .alert("Dictation", isPresented: $alertNote.isPresent(), presenting: alertNote) { _ in
            if let clip = dictator.unfinishedClip {
                Button("Retry") {
                    guard isActive, !dictator.isBusy else { return }
                    startedByHardware = false
                    hardwareCommandSession = nil
                    base = text
                    onStart()
                    dictator.retry(clip.id)
                }
                if !dictator.livePreview.isEmpty {
                    Button("Use live text") {
                        guard isActive, !dictator.isBusy else { return }
                        base = text
                        text = compose(dictator.livePreview)
                    }
                }
                Button("Save audio") { exportDocument = DictationAudioDocument(clip.wav) }
                Button("Later", role: .cancel) {}
            } else {
                if let audio = dictator.shortAudio {
                    Button("Save audio") { exportDocument = DictationAudioDocument(audio) }
                }
                Button("OK", role: .cancel) {}
            }
        } message: { Text($0) }
        .modifier(DictationExporter(document: $exportDocument))
    }

    private func startDictation(startedByHardware: Bool) {
        // One microphone: a command capture running elsewhere gives way to this composer.
        let center = VoiceCommandCenter.shared
        if center.isCapturing { center.cancelCapture() }
        self.startedByHardware = startedByHardware
        hardwareCommandSession = startedByHardware ? VoiceCapture(scope: center.scope) : nil
        base = text
        onStart()
        let meter = meter
        dictator.levelHandler = { [weak meter] level in meter?.push(level) }
        // Agent names and aliases join the vocabulary so they are spelled right in the first place.
        dictator.start(context: voicePolicy.allowsAgentCommands ? center.context(adding: context) : context)
        if dictator.state != .recording && dictator.state != .requesting {
            self.startedByHardware = false
            hardwareCommandSession = nil
        }
    }

    /// Acts on a finished hardware dictation (`VoiceCommandDecider`). The live transcript is
    /// already in the field (`base` + transcript); plain dictation leaves it there, exactly as
    /// before. Only a settled transcript sends. The outcome's note shows in the voice island, not
    /// as an alert: an alert would close the picker and block the next button press.
    private func applyVoiceCommand(_ capture: VoiceCapture, _ outcome: SpeechDictator.Outcome) {
        let center = VoiceCommandCenter.shared
        let action = VoiceCommandDecider.decide(
            capture: capture,
            transcript: outcome.transcript,
            transcriptIsFinal: outcome.isFinal,
            matcher: center.matcher,
            currentScope: center.scope,
            surface: .composer,
            policy: voicePolicy
        )
        switch action {
        case .draft:
            break
        case .submitToActive(let message):
            let composed = compose(message)
            text = composed
            // "press enter" alone with nothing typed never sends an empty message.
            guard let onVoiceSubmit,
                  !composed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { break }
            // After this change has reached the parent (its `recording` binding gates Send).
            DispatchQueue.main.async { onVoiceSubmit(composed) }
        case .unsent(let message):
            text = compose(message)
            center.show(.unsettled, note: outcome.note)
            return
        case .notice(.cancelled):
            text = base
        case .notice(let notice):
            // The words stay in the field; nothing is sent or opened.
            center.show(notice, note: outcome.note)
            return
        case .open, .tell, .picker:
            text = base
            center.execute(action, note: outcome.note)
            return
        }
        if let note = outcome.note { center.show(note) }
    }

    /// `message` after what the field held when dictation started.
    private func compose(_ message: String) -> String {
        base.isEmpty ? message : (message.isEmpty ? base : base + " " + message)
    }

    private func syncDJIMicTarget() {
        if shouldRegisterHardwareTarget {
            DJIMicController.shared.registerTarget(id: djiMicTargetID) { event in
                handleHardwareEvent(event)
            }
        } else {
            DJIMicController.shared.unregisterTarget(id: djiMicTargetID)
        }
    }

    private func updateDJIMicTargetHandler() {
        DJIMicController.shared.updateTargetHandler(id: djiMicTargetID) { event in
            handleHardwareEvent(event)
        }
    }

    private func handleHardwareEvent(_ event: DJIMicTargetEvent) {
        switch DJIMicTogglePolicy.resolve(
            event: event,
            state: dictator.state,
            startedByHardware: startedByHardware,
            composerEnabled: isEnabled,
            isCoveredByModal: isModalCovered
        ) {
        case .start:
            startDictation(startedByHardware: true)
        case .stop:
            startedByHardware = false
            dictator.stop()
        case .ignore:
            break
        }
    }
}
