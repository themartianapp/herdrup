import AVFoundation
import AVKit
import HerdrKit
import os
import SwiftUI
import UniformTypeIdentifiers

private let chatFileMediaLog = Logger(subsystem: "herdrup", category: "chat-file-media")

// MARK: - Range-Streaming AVAssetResourceLoaderDelegate

/// Serves `AVURLAsset` byte-range requests directly from `fs.stat_file` + `fs.read_range`
/// so audio and video files stream only the bytes needed for playback and seeking.
final class ChatFileRangeResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let customScheme = "herdr-range"

    private let path: String
    private let mime: String
    private let source: any ChatFileRangeSource
    private let cwd: String?
    private let queue = DispatchQueue(label: "com.jerryfane.herdr.range-loader")
    private let lock = NSLock()
    private var cachedStat: FileStatResult?
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(path: String, mime: String, source: any ChatFileRangeSource, cwd: String?) {
        self.path = path
        self.mime = mime
        self.source = source
        self.cwd = cwd
        super.init()
    }

    /// Creates a custom-scheme URL carrying the file's extension so AVFoundation knows its container type.
    static func assetURL(for file: ChatFile) -> URL {
        // A name like "voice.m4a [1]" must not trap: only letters and digits make an extension.
        let ext = file.fileExtension.isEmpty || !file.fileExtension.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
            ? "bin" : file.fileExtension
        let safeID = file.id.replacingOccurrences(of: "/", with: "_")
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "media"
        return URL(string: "\(customScheme)://file/\(safeID).\(ext)")!
    }

    var delegateQueue: DispatchQueue { queue }

    func cancelAll() {
        let tasks: [Task<Void, Never>] = lock.withLock {
            let values = Array(activeTasks.values)
            activeTasks.removeAll()
            return values
        }
        for task in tasks { task.cancel() }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard loadingRequest.request.url?.scheme == Self.customScheme else {
            return false
        }
        let key = ObjectIdentifier(loadingRequest)
        let task = Task { [weak self] in
            guard let self else {
                loadingRequest.finishLoading(with: CancellationError())
                return
            }
            defer {
                self.lock.withLock { _ = self.activeTasks.removeValue(forKey: key) }
            }
            await self.handle(loadingRequest)
        }
        lock.withLock { activeTasks[key] = task }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let key = ObjectIdentifier(loadingRequest)
        let task = lock.withLock { activeTasks.removeValue(forKey: key) }
        task?.cancel()
    }

    private func handle(_ request: AVAssetResourceLoadingRequest) async {
        do {
            let stat = try await resolveStat()
            try Task.checkCancellation()

            if let info = request.contentInformationRequest {
                info.isByteRangeAccessSupported = true
                info.contentLength = Int64(stat.size)
                info.contentType = Self.utTypeIdentifier(mime: stat.mime.isEmpty ? mime : stat.mime, path: path)
            }

            if let dataRequest = request.dataRequest {
                var offset = UInt64(max(0, dataRequest.currentOffset))
                let requestedEnd: UInt64
                if dataRequest.requestsAllDataToEndOfResource {
                    requestedEnd = stat.size
                } else {
                    requestedEnd = min(stat.size, offset + UInt64(max(0, dataRequest.requestedLength)))
                }

                while offset < requestedEnd {
                    try Task.checkCancellation()
                    let remaining = requestedEnd - offset
                    let chunkLength = Int(min(remaining, UInt64(ChatFileLimits.defaultChunkBytes)))
                    let result = try await ChatFileReader.readWindow(
                        path: path,
                        source: source,
                        offset: offset,
                        length: chunkLength,
                        version: stat.version,
                        cwd: cwd
                    )
                    guard let bytes = result.data else {
                        throw ChatFileLoadError.corrupted("The host returned malformed media bytes.")
                    }
                    if !bytes.isEmpty {
                        dataRequest.respond(with: bytes)
                        offset += UInt64(bytes.count)
                    }
                    if result.eof || bytes.isEmpty {
                        break
                    }
                }
            }

            request.finishLoading()
        } catch {
            request.finishLoading(with: error)
        }
    }

    private func resolveStat() async throws -> FileStatResult {
        if let existing = lock.withLock({ cachedStat }) {
            return existing
        }
        let fresh = try await source.stat(path: path)
        try ChatFileReader.verifyResolvedStat(fresh, cwd: cwd)
        lock.withLock { cachedStat = fresh }
        return fresh
    }

    private static func utTypeIdentifier(mime: String, path: String) -> String {
        let cleanMime = mime.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? mime
        if let ut = UTType(mimeType: cleanMime) {
            return ut.identifier
        }
        let ext = ChatFileKind.fileExtension(for: path)
        if !ext.isEmpty, let ut = UTType(filenameExtension: ext) {
            return ut.identifier
        }
        return UTType.data.identifier
    }
}

// MARK: - Playback Controller & View

/// Manages an `AVPlayer` for `ChatFileMediaView` (either range-streamed over `fs.read_range`
/// or playing a local staged file URL).
@MainActor @Observable
final class ChatFileMediaController {
    static let speeds: [Float] = [1.0, 1.25, 1.5, 2.0]

    let player: AVPlayer
    let isVideo: Bool

    private(set) var isPlaying = false
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var speedIndex = 0
    private(set) var failureMessage: String?

    @ObservationIgnored private let resourceLoader: ChatFileRangeResourceLoader?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var rateObservation: NSKeyValueObservation?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var durationTask: Task<Void, Never>?
    @ObservationIgnored var onControlsChanged: (() -> Void)?

    var speed: Float { Self.speeds[speedIndex] }
    var speedLabel: String {
        switch speed {
        case 1.0: return "1×"
        case 1.25: return "1.25×"
        case 1.5: return "1.5×"
        default: return "2×"
        }
    }

    /// Initializes a range-streaming player backed by `fs.read_range`.
    convenience init(file: ChatFile, source: any ChatFileRangeSource, cwd: String?) {
        let loader = ChatFileRangeResourceLoader(path: file.path, mime: file.mime, source: source, cwd: cwd)
        let asset = AVURLAsset(url: ChatFileRangeResourceLoader.assetURL(for: file))
        asset.resourceLoader.setDelegate(loader, queue: loader.delegateQueue)
        self.init(asset: asset, isVideo: file.kind == .video, resourceLoader: loader)
    }

    /// Initializes a local-file player (used for preloaded fixtures or legacy-host downloads).
    convenience init(localURL: URL, isVideo: Bool) {
        let asset = AVURLAsset(url: localURL)
        self.init(asset: asset, isVideo: isVideo, resourceLoader: nil)
    }

    private init(asset: AVURLAsset, isVideo: Bool, resourceLoader: ChatFileRangeResourceLoader?) {
        self.isVideo = isVideo
        self.resourceLoader = resourceLoader
        let item = AVPlayerItem(asset: asset)
        self.player = AVPlayer(playerItem: item)
        self.player.actionAtItemEnd = .pause

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        self.timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                let secs = time.seconds
                if secs.isFinite && secs >= 0 { self.currentTime = secs }
            }
        }

        self.rateObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let playing = player.timeControlStatus == .playing
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isPlaying != playing {
                    self.isPlaying = playing
                    self.onControlsChanged?()
                }
            }
        }

        self.statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            if item.status == .failed {
                let msg: String
                if let err = item.error {
                    chatFileMediaLog.warning("AVPlayerItem failed: \(String(describing: err), privacy: .public)")
                    msg = ChatFileLoadError.plainMessage(for: err, fallback: "This media file could not be played.")
                } else {
                    msg = "This media file could not be played."
                }
                Task { @MainActor [weak self] in
                    self?.failureMessage = msg
                }
            }
        }

        self.endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isPlaying = false
                if self.duration > 0 { self.currentTime = self.duration }
                self.onControlsChanged?()
            }
        }

        self.durationTask = Task { [weak self] in
            if let loaded = try? await asset.load(.duration) {
                let secs = loaded.seconds
                if !Task.isCancelled, secs.isFinite, secs > 0 {
                    self?.duration = secs
                }
            }
        }
    }

    func togglePlayPause() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if duration > 0, currentTime >= duration - 0.1 {
                seek(to: 0)
            }
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try? AVAudioSession.sharedInstance().setActive(true)
            player.playImmediately(atRate: speed)
            isPlaying = true
        }
        onControlsChanged?()
    }

    func skip(by delta: Double) {
        let upper = duration > 0 ? duration : max(currentTime + max(0, delta), 0)
        seek(to: min(max(0, currentTime + delta), upper))
    }

    func seek(to seconds: Double) {
        let clamped = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
        currentTime = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func cycleSpeed() {
        speedIndex = (speedIndex + 1) % Self.speeds.count
        if isPlaying { player.rate = speed }
        onControlsChanged?()
    }

    func teardown() {
        durationTask?.cancel()
        durationTask = nil
        resourceLoader?.cancelAll()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        rateObservation?.invalidate()
        statusObservation?.invalidate()
        timeObserver = nil
        endObserver = nil
        rateObservation = nil
        statusObservation = nil
        player.pause()
        isPlaying = false
    }

    func makeControls() -> [ViewerControl] {
        [
            ViewerControl(
                id: "media-back",
                label: "Back 15 seconds",
                icon: "gobackward.15"
            ) { [weak self] in
                self?.skip(by: -15)
            },
            ViewerControl(
                id: "media-play-pause",
                label: isPlaying ? "Pause" : "Play",
                icon: isPlaying ? "pause.fill" : "play.fill"
            ) { [weak self] in
                self?.togglePlayPause()
            },
            ViewerControl(
                id: "media-forward",
                label: "Forward 15 seconds",
                icon: "goforward.15"
            ) { [weak self] in
                self?.skip(by: 15)
            },
            ViewerControl(
                id: "media-speed",
                label: "Playback speed \(speedLabel)",
                icon: "",
                value: speedLabel
            ) { [weak self] in
                self?.cycleSpeed()
            },
        ]
    }
}

/// In-panel AVKit audio/video viewer. Streams byte ranges via `fs.read_range` when supported.
struct ChatFileMediaView: View {
    let file: ChatFile
    let controller: ChatFileMediaController
    var onControlsChange: ([ViewerControl]) -> Void
    var onError: (ChatFileLoadError) -> Void

    var body: some View {
        Group {
            if controller.isVideo {
                VideoPlayer(player: controller.player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Palette.groundMachine)
                    .accessibilityIdentifier("chat-file-video-view")
            } else {
                audioStage
                    .accessibilityIdentifier("chat-file-audio-view")
            }
        }
        .onAppear {
            controller.onControlsChanged = {
                onControlsChange(controller.makeControls())
            }
            onControlsChange(controller.makeControls())
            if let message = controller.failureMessage {
                onError(.corrupted(message))
            }
        }
        .onChange(of: controller.failureMessage) { _, message in
            if let message {
                onError(.corrupted(message))
            }
        }
        .onDisappear {
            controller.teardown()
        }
    }

    private var audioStage: some View {
        VStack(spacing: DesignTokens.Space.stackLarge) {
            Spacer(minLength: 0)

            ZStack {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .fill(Palette.surface)
                    .frame(width: 96, height: 96)
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                            .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
                    )
                Image(systemName: "waveform")
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(Palette.text)
            }

            VStack(spacing: DesignTokens.Space.stackTight) {
                Text(file.title)
                    .font(Typography.app(DesignTokens.Text.CardTitle.size, DesignTokens.Text.CardTitle.weight))
                    .foregroundStyle(Palette.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(file.cardSubtitle(durationSeconds: controller.duration > 0 ? controller.duration : nil))
                    .font(Typography.app(DesignTokens.Text.PillDetail.size))
                    .foregroundStyle(Palette.textDim)
            }

            VStack(spacing: DesignTokens.Space.stackSmall) {
                Slider(
                    value: Binding(
                        get: { controller.currentTime },
                        set: { controller.seek(to: $0) }
                    ),
                    in: 0...max(controller.duration, 1)
                )
                .tint(Palette.brand)

                HStack {
                    Text(ChatFile.formattedDuration(controller.currentTime))
                        .font(Typography.machine(DesignTokens.Text.CardSubtitle.size))
                        .foregroundStyle(Palette.textDim)
                        .monospacedDigit()
                    Spacer()
                    Text(ChatFile.formattedDuration(controller.duration))
                        .font(Typography.machine(DesignTokens.Text.CardSubtitle.size))
                        .foregroundStyle(Palette.textDim)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, DesignTokens.Space.screenInset)

            HStack(spacing: DesignTokens.Space.rowLead) {
                Button { controller.skip(by: -15) } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textDim)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Back 15 seconds")

                Button { controller.togglePlayPause() } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Palette.onAccent)
                        .frame(width: 56, height: 56)
                        .background(Palette.brand, in: Circle())
                }
                .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")

                Button { controller.skip(by: 15) } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textDim)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Forward 15 seconds")
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)
        }
        .padding(DesignTokens.Space.screenInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.ground)
    }
}
