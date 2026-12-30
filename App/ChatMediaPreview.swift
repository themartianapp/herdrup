import AVFoundation
import AVKit
import HerdrKit
import SwiftUI

private typealias MediaSpace = DesignTokens.Space
private typealias MediaSize = DesignTokens.Size
private typealias MediaRadius = DesignTokens.Radius
private typealias MediaText = DesignTokens.Text

enum ChatMediaKind: Equatable, Sendable {
    case audio
    case video

    static let audioExtensions: Set<String> = ["mp3", "m4a", "wav", "aac", "aiff", "caf", "flac"]
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]

    static func classify(name: String, mime: String?) -> ChatMediaKind? {
        let ext = (name as NSString).pathExtension.lowercased()
        if audioExtensions.contains(ext) { return .audio }
        if videoExtensions.contains(ext) { return .video }
        if let mime = mime?.lowercased() {
            if mime.hasPrefix("audio/") { return .audio }
            if mime.hasPrefix("video/") { return .video }
        }
        return nil
    }
}

struct ChatInlineMedia: Identifiable, Equatable {
    let id = UUID()
    let messageID: String
    let url: URL
    let kind: ChatMediaKind
    let name: String
    let metaLine: String

    static func make(message: GramMessage, file: GramFile, url: URL, kind: ChatMediaKind) -> ChatInlineMedia {
        let typeLabel = GramAgentFiles.fileTypeLabel(for: file)
        let source = message.isFromAgent ? "from \(message.from)" : "You"
        let time = message.createdAt.formatted(date: .omitted, time: .shortened)
        let meta = "\(typeLabel) · \(file.displaySize) · \(source) · \(time)"
        return ChatInlineMedia(
            messageID: message.id,
            url: url,
            kind: kind,
            name: file.name,
            metaLine: meta
        )
    }
}

/// Isolated playback state for inline audio/video in the Preview tab.
///
/// Periodic time updates mutate only this object, which is read only by the small
/// scrubber/controls views inside `ChatMediaPreview` — never by `TerminalPaneContent`
/// or `ChatToolsPanel`.
@MainActor @Observable
final class ChatMediaPlayerController {
    static let speeds: [Float] = [1.0, 1.25, 1.5, 2.0]

    private(set) var player: AVPlayer
    let url: URL
    let kind: ChatMediaKind

    enum PlaybackFailure { case retryable, unsupported }
    private(set) var failure: PlaybackFailure?
    var isUnplayable: Bool { failure == .unsupported }
    private(set) var isPlaying = false
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var speedIndex = 0
    private(set) var waveformBars: [CGFloat] = []

    var speed: Float { Self.speeds[speedIndex] }
    var speedLabel: String {
        switch speed {
        case 1.0: "1×"
        case 1.25: "1.25×"
        case 1.5: "1.5×"
        default: "2×"
        }
    }

    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var interruptObserver: NSObjectProtocol?
    @ObservationIgnored private var rateObservation: NSKeyValueObservation?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var durationTask: Task<Void, Never>?
    @ObservationIgnored private var waveformTask: Task<Void, Never>?
    @ObservationIgnored private var sessionActive = false
    /// Play once, the first time the player is on screen and allowed to play (`startIfPending`);
    /// never again by itself after a pause, the end, or the view being rebuilt.
    @ObservationIgnored private var autoPlayPending: Bool

    init(url: URL, kind: ChatMediaKind, autoPlay: Bool) {
        self.url = url
        self.kind = kind
        self.autoPlayPending = autoPlay
        let item = AVPlayerItem(url: url)
        self.player = AVPlayer(playerItem: item)
        observePlayback(item)

        self.interruptObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                guard let self else { return }
                if rawType == AVAudioSession.InterruptionType.began.rawValue {
                    self.pause()
                }
            }
        }

        self.durationTask = Task { [weak self] in
            let asset = AVURLAsset(url: url)
            if let loaded = try? await asset.load(.duration) {
                let secs = loaded.seconds
                if !Task.isCancelled, secs.isFinite, secs > 0 {
                    self?.duration = secs
                }
            }
        }

        if kind == .audio {
            self.waveformTask = Task.detached(priority: .utility) { [weak self] in
                let bars = Self.sampleWaveformBars(url: url, count: 48)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self?.waveformBars = bars
                }
            }
        }
    }

    private func observePlayback(_ item: AVPlayerItem) {
        player.actionAtItemEnd = .pause
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak item] time in
            MainActor.assumeIsolated {
                guard let self, let item, self.player.currentItem === item, self.failure == nil else { return }
                let seconds = time.seconds
                if seconds.isFinite && seconds >= 0 {
                    self.currentTime = seconds
                }
            }
        }

        rateObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self, weak player] in
                guard let self, let player, self.player === player, self.rateObservation != nil else { return }
                self.isPlaying = self.failure == nil && player.timeControlStatus == .playing
            }
        }

        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, self.player.currentItem === item, self.statusObservation != nil else { return }
                self.playbackFailed(item.error)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.player.currentItem === item else { return }
                self.isPlaying = false
                self.currentTime = self.duration > 0 ? self.duration : self.currentTime
                self.deactivateSession()
            }
        }
    }

    func playbackFailed(_ error: Error?) {
        autoPlayPending = false
        pause()
        switch (error as? AVError)?.code {
        case .fileFormatNotRecognized, .fileFailedToParse, .decodeFailed, .decoderNotFound:
            failure = .unsupported
        default:
            failure = .retryable
        }
    }

    func startIfPending() {
        guard autoPlayPending else { return }
        autoPlayPending = false
        play()
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard !isUnplayable else { return }
        let restart = duration > 0 && currentTime >= duration - 0.1
        if failure == .retryable {
            // A media-services reset can invalidate the player itself. Rebuild only on Play.
            removePlaybackObservers()
            let item = AVPlayerItem(url: url)
            player = AVPlayer(playerItem: item)
            failure = nil
            observePlayback(item)
            seek(to: restart ? 0 : currentTime)
        } else if restart {
            seek(to: 0)
        }
        activateSession()
        player.playImmediately(atRate: speed)
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
        deactivateSession()
    }

    func stop() {
        player.pause()
        isPlaying = false
        deactivateSession()
    }

    func skip(by delta: Double) {
        let upper = duration > 0 ? duration : max(currentTime + max(0, delta), 0)
        let target = min(max(0, currentTime + delta), upper)
        seek(to: target)
    }

    func seek(to seconds: Double) {
        let clamped = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
        currentTime = clamped
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func cycleSpeed() {
        speedIndex = (speedIndex + 1) % Self.speeds.count
        if isPlaying {
            player.rate = speed
        }
    }

    func teardown() {
        durationTask?.cancel()
        waveformTask?.cancel()
        durationTask = nil
        waveformTask = nil
        if let interruptObserver {
            NotificationCenter.default.removeObserver(interruptObserver)
            self.interruptObserver = nil
        }
        removePlaybackObservers()
        pause()
    }

    private func removePlaybackObservers() {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        rateObservation?.invalidate()
        rateObservation = nil
        statusObservation?.invalidate()
        statusObservation = nil
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            sessionActive = true
        } catch {
            sessionActive = false
        }
    }

    private func deactivateSession() {
        guard sessionActive else { return }
        sessionActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Cheap, bounded byte-window sampling off the main thread (never decodes the whole
    /// audio file). Produces normalized bar heights in `0.18...1.0`.
    nonisolated private static func sampleWaveformBars(url: URL, count: Int) -> [CGFloat] {
        guard count > 0,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
              fileSize > 0,
              let handle = try? FileHandle(forReadingFrom: url)
        else {
            return defaultWaveformBars(count: count)
        }
        defer { try? handle.close() }

        let windowSize = 256
        var raw: [Double] = []
        raw.reserveCapacity(count)

        for i in 0..<count {
            let offset = (fileSize * UInt64(i)) / UInt64(count)
            do {
                try handle.seek(toOffset: offset)
                if let chunk = try handle.read(upToCount: windowSize), !chunk.isEmpty {
                    var sum = 0.0
                    for byte in chunk {
                        let centered = abs(Double(byte) - 128.0) / 128.0
                        sum += centered
                    }
                    raw.append(sum / Double(chunk.count))
                } else {
                    raw.append(0.25)
                }
            } catch {
                raw.append(0.25)
            }
        }

        let lo = raw.min() ?? 0
        let hi = raw.max() ?? 1
        let span = hi - lo
        if span < 0.02 {
            return defaultWaveformBars(count: count)
        }
        return raw.map { value in
            let norm = (value - lo) / span
            return CGFloat(0.18 + 0.82 * norm)
        }
    }

    nonisolated private static func defaultWaveformBars(count: Int) -> [CGFloat] {
        (0..<count).map { i in
            let wave = abs(sin(Double(i) * 0.7) * cos(Double(i) * 0.23))
            return CGFloat(0.22 + 0.74 * wave)
        }
    }

    deinit {
        durationTask?.cancel()
        waveformTask?.cancel()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if let interruptObserver {
            NotificationCenter.default.removeObserver(interruptObserver)
        }
        rateObservation?.invalidate()
        statusObservation?.invalidate()
    }
}

struct ChatMediaPreview: View {
    let media: ChatInlineMedia
    /// Owned by `ChatTools`, so it outlives this view.
    let controller: ChatMediaPlayerController
    let isPlaybackAllowed: Bool
    let onBack: () -> Void

    @State private var showingFullScreen = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MediaSpace.stackLarge) {
                headerRow
                if controller.isUnplayable {
                    unplayableCard
                } else {
                    switch media.kind {
                    case .audio:
                        audioCard
                    case .video:
                        videoCard
                    }
                }
            }
            .padding(MediaSpace.screenInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("preview-media-player")
        .onAppear {
            if isPlaybackAllowed { controller.startIfPending() }
        }
        .onChange(of: isPlaybackAllowed) { _, allowed in
            if allowed {
                controller.startIfPending()
            } else {
                controller.pause()
            }
        }
        .onChange(of: controller.failure) { _, failure in
            if failure != nil { showingFullScreen = false }
        }
        // Paused, not torn down: `ChatTools` keeps the player, and coming back shows it where
        // it was, still paused.
        .onDisappear {
            if !showingFullScreen {
                controller.pause()
            }
        }
        .fullScreenCover(isPresented: $showingFullScreen) {
            ChatMediaFullScreenView(media: media, controller: controller) {
                showingFullScreen = false
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: MediaSpace.stackMedium) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: MediaSize.icon, weight: .medium))
                    .foregroundStyle(Palette.text)
                    .frame(width: MediaSize.control, height: MediaSize.control)
                    .gramGlass(Circle()).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to files")
            .accessibilityIdentifier("preview-media-back")

            VStack(alignment: .leading, spacing: MediaSpace.stackTight) {
                Text(media.name)
                    .font(Typography.app(MediaText.PillName.size, .semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("chat-preview-path")
                Text(media.metaLine)
                    .font(Typography.machine(MediaText.AccountLabel.size))
                    .foregroundStyle(Palette.textFaint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !controller.isUnplayable {
                Button {
                    showingFullScreen = true
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: MediaSize.icon, weight: .medium))
                        .foregroundStyle(Palette.text)
                        .frame(width: MediaSize.control, height: MediaSize.control)
                        .gramGlass(Circle()).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Full screen")
                .accessibilityIdentifier("preview-media-fullscreen")
                .help("Full screen")
            }
        }
    }

    private var unplayableCard: some View {
        let shape = RoundedRectangle(cornerRadius: MediaRadius.card, style: .continuous)
        return HStack(spacing: MediaSpace.stackLarge) {
            Text("This file can't be played here.")
                .font(Typography.app(MediaText.CardSubtitle.size))
                .foregroundStyle(Palette.textDim)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("preview-media-unplayable")
            ChatMediaShareLink(url: media.url)
        }
        .padding(MediaSpace.screenInset)
        .background(Palette.surface, in: shape)
        .overlay(shape.strokeBorder(Palette.hairlineQuiet, lineWidth: MediaSize.hairline).allowsHitTesting(false))
    }

    private var audioCard: some View {
        let shape = RoundedRectangle(cornerRadius: MediaRadius.card, style: .continuous)
        return VStack(spacing: MediaSpace.stackLarge) {
            ChatMediaWaveformScrubber(controller: controller)
            ChatMediaTransportControls(controller: controller, shareURL: media.url, prominentPlay: true)
        }
        .padding(MediaSpace.screenInset)
        .background(Palette.surface, in: shape)
        .overlay(shape.strokeBorder(Palette.hairlineQuiet, lineWidth: MediaSize.hairline).allowsHitTesting(false))
    }

    private var videoCard: some View {
        let shape = RoundedRectangle(cornerRadius: MediaRadius.card, style: .continuous)
        return VStack(spacing: MediaSpace.stackLarge) {
            VideoPlayer(player: controller.player)
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(shape)
                .overlay(shape.strokeBorder(Palette.hairlineQuiet, lineWidth: MediaSize.hairline).allowsHitTesting(false))
            ChatMediaTransportControls(controller: controller, shareURL: media.url, prominentPlay: false)
                .padding(MediaSpace.stackLarge)
                .background(Palette.surface, in: shape)
                .overlay(shape.strokeBorder(Palette.hairlineQuiet, lineWidth: MediaSize.hairline).allowsHitTesting(false))
        }
    }
}

/// Isolated scrubber + timestamps view: periodic time updates invalidate only this subview.
private struct ChatMediaWaveformScrubber: View {
    let controller: ChatMediaPlayerController
    @State private var scrubbingProgress: Double?

    private var progress: Double {
        if let scrubbingProgress { return scrubbingProgress }
        guard controller.duration > 0 else { return 0 }
        return min(max(0, controller.currentTime / controller.duration), 1)
    }

    private var shownElapsed: Double {
        if let scrubbingProgress, controller.duration > 0 {
            return scrubbingProgress * controller.duration
        }
        return controller.currentTime
    }

    private var shownRemaining: Double {
        guard controller.duration > 0 else { return 0 }
        return max(0, controller.duration - shownElapsed)
    }

    var body: some View {
        VStack(spacing: MediaSpace.stackMedium) {
            GeometryReader { proxy in
                let bars = controller.waveformBars
                let count = max(bars.count, 1)
                let playedIndex = Int((progress * Double(count)).rounded(.down))
                HStack(alignment: .center, spacing: MediaSpace.stackTight) {
                    ForEach(0..<bars.count, id: \.self) { idx in
                        Capsule()
                            .fill(idx < playedIndex ? Palette.brand : Palette.textFaint)
                            .frame(maxWidth: .infinity)
                            .frame(height: max(MediaSpace.stackSmall, proxy.size.height * bars[idx]))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard proxy.size.width > 0 else { return }
                            scrubbingProgress = min(max(0, value.location.x / proxy.size.width), 1)
                        }
                        .onEnded { value in
                            defer { scrubbingProgress = nil }
                            guard proxy.size.width > 0, controller.duration > 0 else { return }
                            let fraction = min(max(0, value.location.x / proxy.size.width), 1)
                            controller.seek(to: fraction * controller.duration)
                        }
                )
            }
            .frame(height: MediaSize.rail)
            .accessibilityElement()
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(Self.formatTime(shownElapsed)) of \(Self.formatTime(controller.duration))")
            .accessibilityAdjustableAction { direction in
                controller.skip(by: direction == .increment ? 15 : -15)
            }

            HStack {
                Text(Self.formatTime(shownElapsed))
                Spacer(minLength: 0)
                Text(controller.duration > 0 ? "−\(Self.formatTime(shownRemaining))" : "0:00")
            }
            .font(Typography.machine(MediaText.AccountLabel.size).monospacedDigit())
            .foregroundStyle(Palette.textFaint)
        }
    }

    private static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }
}

private struct ChatMediaTransportControls: View {
    let controller: ChatMediaPlayerController
    let shareURL: URL
    let prominentPlay: Bool

    var body: some View {
        HStack(spacing: MediaSpace.stackLarge) {
            Button {
                controller.cycleSpeed()
            } label: {
                Text(controller.speedLabel)
                    .font(Typography.app(MediaText.CardSubtitle.size, .semibold))
                    .foregroundStyle(Palette.textDim)
                    .padding(.horizontal, MediaSpace.stackMedium)
                    .padding(.vertical, MediaSpace.stackTight)
                    .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: MediaSize.hairline))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Playback speed \(controller.speedLabel)")
            .accessibilityIdentifier("preview-media-speed")

            Spacer(minLength: 0)

            Button {
                controller.skip(by: -15)
            } label: {
                Image(systemName: "gobackward.15")
                    .font(.system(size: MediaSize.avatarGlyphPhone, weight: .medium))
                    .foregroundStyle(Palette.text)
                    .frame(width: MediaSize.control, height: MediaSize.control)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back 15 seconds")
            .accessibilityIdentifier("preview-media-back-15")

            Button {
                controller.togglePlayPause()
            } label: {
                let diameter = prominentPlay ? MediaSize.topBar : MediaSize.topBarRow
                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: MediaSize.avatarGlyphSidebar, weight: .semibold))
                    .foregroundStyle(Palette.ground)
                    .frame(width: diameter, height: diameter)
                    .background(Palette.text, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("preview-media-play-pause")

            Button {
                controller.skip(by: 15)
            } label: {
                Image(systemName: "goforward.15")
                    .font(.system(size: MediaSize.avatarGlyphPhone, weight: .medium))
                    .foregroundStyle(Palette.text)
                    .frame(width: MediaSize.control, height: MediaSize.control)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Forward 15 seconds")
            .accessibilityIdentifier("preview-media-forward-15")

            Spacer(minLength: 0)

            ChatMediaShareLink(url: shareURL)
        }
    }
}

private struct ChatMediaShareLink: View {
    let url: URL

    var body: some View {
        ShareLink(item: url) {
            Text("Share")
                .font(Typography.app(MediaText.CardSubtitle.size, .semibold))
                .foregroundStyle(Palette.textDim)
                .padding(.horizontal, MediaSpace.stackMedium)
                .padding(.vertical, MediaSpace.stackTight)
                .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: MediaSize.hairline))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Share file")
        .accessibilityIdentifier("preview-media-share")
    }
}

private struct ChatMediaFullScreenView: View {
    let media: ChatInlineMedia
    let controller: ChatMediaPlayerController
    let onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                switch media.kind {
                case .video:
                    VideoPlayer(player: controller.player)
                        .ignoresSafeArea(edges: .bottom)
                case .audio:
                    VStack(spacing: MediaSpace.screenInset) {
                        Spacer(minLength: 0)
                        VStack(spacing: MediaSpace.stackSmall) {
                            Text(media.name)
                                .font(Typography.app(MediaText.BarTitle.size, .semibold))
                                .foregroundStyle(Palette.text)
                                .multilineTextAlignment(.center)
                            Text(media.metaLine)
                                .font(Typography.machine(MediaText.CardSubtitle.size))
                                .foregroundStyle(Palette.textFaint)
                        }
                        ChatMediaWaveformScrubber(controller: controller)
                            .padding(.horizontal, MediaSpace.screenInset)
                        ChatMediaTransportControls(controller: controller, shareURL: media.url, prominentPlay: true)
                            .padding(.horizontal, MediaSpace.screenInset)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Palette.ground)
                }
            }
            .navigationTitle(media.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onDismiss)
                }
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: media.url)
                }
            }
        }
    }
}
