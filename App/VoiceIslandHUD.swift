import HerdrKit
import SwiftUI
import UIKit

/// The voice-command pop-up (owner pick "A · Island", 2026-12): a pure black shape that grows out
/// of the Dynamic Island so it reads as the hardware itself.
///
/// - **Waiting** (listening, nothing heard yet): a pill hugging the island, a live four-bar
///   waveform in the left ear and the elapsed time in the right. It stays clear of the status
///   bar's clock and icons. A tap opens it to the full card (send and close).
/// - **Hearing**, **transcribing**, the **picker** and a **message**: the island opens downward
///   into a card: a header level with the island (recording dot or spinner, a micro label, the
///   timer, a small round close button), then the words, and the waveform with one round brand
///   send button that finishes the capture (owner pick "C · One send button", 2026-12-14).
///
/// Without a Dynamic Island (iPad, Mac, notch and Home-button iPhones, landscape) the same shapes
/// float under the top safe area (`DynamicIslandGeometry`).
struct VoiceIslandHUD: View {
    enum Content: Equatable {
        case waiting
        case hearing(String)
        case transcribing(String)
        case message(String)
        case picker(VoiceCommandPicker, note: String?)

        /// What the pop-up morphs between; the words changing inside one step is not a step.
        fileprivate enum Step { case waiting, hearing, transcribing, message, picker }

        fileprivate var step: Step {
            switch self {
            case .waiting: return .waiting
            case .hearing: return .hearing
            case .transcribing: return .transcribing
            case .message: return .message
            case .picker: return .picker
            }
        }
    }

    let content: Content?
    @ObservedObject var center: VoiceCommandCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The waiting pill was tapped open: the card with send and close before any words.
    @State private var opened = false
    /// When the capture stopped listening: the transcribing timer holds still there.
    @State private var stoppedAt: Date?

    var body: some View {
        // The window-wide reader exists only while the island shows. Mounted all the time it kept
        // every screen beneath from lifting its composer over the keyboard (guest pane UI tests).
        ZStack {
            if let content {
                GeometryReader { proxy in
                    island(content, layout: Self.layout(for: proxy))
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                }
                .ignoresSafeArea(.container, edges: .top)
                .transition(appearTransition)
            }
        }
        // On a phone with an island the open card covers the status bar's row (its header sits
        // level with the island), as a system island does; the waiting pill fits between the clock
        // and the icons. On iPad, Mac and Home-button phones the card floats below the bar.
        .statusBarHidden(Self.openCardHidesStatusBar && (content.map { !isCompact($0) } ?? false))
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: content?.step)
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: opened)
        .onChange(of: content?.step) { _, step in
            if step != .waiting { opened = false }
            stoppedAt = step == .transcribing ? Date() : nil
        }
    }

    // MARK: - Geometry

    private static let idiom: DynamicIslandGeometry.Idiom = {
        switch UIDevice.current.userInterfaceIdiom {
        case .phone: return .phone
        case .mac: return .mac
        default: return .pad
        }
    }()

    private static let openCardHidesStatusBar: Bool = {
        let screen = UIScreen.main.nativeBounds
        return DynamicIslandGeometry.openCardHidesStatusBar(idiom: idiom, screenWidth: Double(screen.width),
                                                            screenHeight: Double(screen.height))
    }()

    private static func layout(for proxy: GeometryProxy) -> DynamicIslandGeometry.Layout {
        let width = Double(proxy.size.width)
        let top = Double(proxy.safeAreaInsets.top)
        let island = DynamicIslandGeometry.island(idiom: idiom, isPortrait: proxy.size.height > proxy.size.width,
                                                  topSafeAreaInset: top, screenWidth: width)
        return DynamicIslandGeometry.layout(island: island, screenWidth: width, topSafeAreaInset: top,
                                            screenInset: Double(DesignTokens.Space.screenInset),
                                            floatingGap: Double(DesignTokens.Space.stackSmall))
    }

    private func isCompact(_ content: Content) -> Bool {
        content == .waiting && !opened
    }

    // MARK: - The shape

    @ViewBuilder
    private func island(_ content: Content, layout: DynamicIslandGeometry.Layout) -> some View {
        let compact = isCompact(content)
        let x = CGFloat(compact ? layout.compact.x : layout.expandedX)
        let y = CGFloat(compact ? layout.compact.y : layout.expandedTop)
        let width = CGFloat(compact ? layout.compact.width : layout.expandedWidth)
        let radius = compact ? IslandMetrics.compactHeight / 2 : CGFloat(DynamicIslandGeometry.expandedCornerRadius)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Group {
            if compact {
                compactBody
                    .transition(.opacity)
            } else {
                expandedBody(content, attached: layout.attachedToIsland)
                    .transition(.opacity)
            }
        }
        .frame(width: width, alignment: .topLeading)
        .clipShape(shape)
        // Outside the clip, so the glow can spread past the edge.
        .background { IslandGlow(shape: shape, glowing: content.step == .hearing) }
        .contentShape(shape)
        .environment(center.meter)
        .padding(.leading, x)
        .padding(.top, y)
        // Under Reduce Motion the pill and the card are two views that cross-fade
        // (`appearTransition` is a fade there) instead of one shape that morphs.
        .id(reduceMotion ? AnyHashable(compact) : AnyHashable(0))
        .transition(appearTransition)
    }

    /// Grows down out of the island; fades only under Reduce Motion.
    private var appearTransition: AnyTransition {
        guard AppMotion.allowed else { return .identity }
        if reduceMotion { return .opacity }
        return .scale(scale: 0.6, anchor: .top).combined(with: .opacity)
    }

    // MARK: - Waiting

    private var compactBody: some View {
        HStack(spacing: 0) {
            IslandWaveform(bars: .compact)
                .frame(width: IslandMetrics.compactWaveformWidth, height: IslandMetrics.compactWaveformHeight)
            Spacer(minLength: 0)
            IslandTimer(size: IslandMetrics.compactTimerSize, stoppedAt: nil)
        }
        .padding(.leading, IslandMetrics.compactLeading)
        .padding(.trailing, IslandMetrics.compactTrailing)
        .frame(height: IslandMetrics.compactHeight)
        .contentShape(Rectangle())
        .onTapGesture { opened = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.listeningLabel)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("voice-command-listening")
        .accessibilityAction { opened = true }
        .accessibilityAction(named: "Done") { center.stopCapture() }
        .accessibilityAction(named: "Cancel") { center.cancelCapture(discard: true) }
        .onAppear { announce(Self.listeningLabel) }
    }

    private static let listeningLabel = "Listening for a command…"

    // MARK: - Expanded

    private func expandedBody(_ content: Content, attached: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            switch content {
            case .waiting:
                header(recording: true)
                spoken(Self.listeningLabel, settled: false)
                waveform(listening: true)
            case .hearing(let heard):
                header(recording: true)
                spoken(heard, settled: true)
                waveform(listening: true)
            case .transcribing(let heard):
                header(recording: false)
                spoken(heard.isEmpty ? "Transcribing…" : heard, settled: false)
                waveform(listening: false)
            case .message(let text):
                Text(text)
                    .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Attached, the line sits under the hardware island, where a header would be.
                    .padding(.top, attached ? IslandMetrics.headerHeight : IslandMetrics.bottomPadding)
                    .accessibilityIdentifier("voice-command-notice")
            case .picker(let picker, let note):
                VoiceIslandPicker(picker: picker, note: note, center: center)
            }
        }
        .padding(.horizontal, IslandMetrics.sidePadding)
        .padding(.bottom, IslandMetrics.bottomPadding)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Voice command")
        .onAppear { announce(content) }
        .onChange(of: content) { _, new in announce(new) }
    }

    private func header(recording: Bool) -> some View {
        HStack(spacing: DesignTokens.Space.stackMedium) {
            if recording {
                RecordingDot()
            } else {
                Spinner(diameter: IslandMetrics.spinner, lineWidth: IslandMetrics.spinnerStroke)
                    .foregroundStyle(Palette.textDim)
            }
            IslandMicroLabel(recording ? micLabel : "Transcribing")
            Spacer(minLength: 0)
            IslandTimer(size: IslandMetrics.timerSize, stoppedAt: recording ? nil : stoppedAt)
            // Cancel: a listening capture is dropped, a transcribing one stops waiting.
            IslandCloseButton(identifier: "voice-command-cancel") { center.cancelCapture(discard: true) }
        }
        .frame(height: IslandMetrics.headerHeight)
    }

    /// "DJI Mic" when the transmitter started the capture (in the app, or through the "Tap to
    /// dictate" notification its background press posts); otherwise "Listening".
    private var micLabel: String {
        switch center.captureSource {
        case .djiMic, .notification: return "DJI Mic"
        case .intent, .keyboard, nil: return "Listening"
        }
    }

    /// The words: the newest stay in view (the start truncates first) within three lines.
    private func spoken(_ text: String, settled: Bool) -> some View {
        Text(text)
            .font(Typography.app(IslandMetrics.transcriptSize))
            .foregroundStyle(settled ? Palette.text : Palette.textDim)
            .lineLimit(3)
            .truncationMode(.head)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, DesignTokens.Space.stackLarge)
            .accessibilityIdentifier("voice-command-listening")
    }

    /// The waveform, and while listening the send button beside it: it ends the capture and acts
    /// on it (a Shortcut or Control Center start has no button to press again). Transcribing, the
    /// waveform lies flat and only the header's close button remains.
    private func waveform(listening: Bool) -> some View {
        HStack(spacing: DesignTokens.Space.stackLarge) {
            IslandWaveform(bars: listening ? .strip : .flat)
                .frame(height: IslandMetrics.waveformHeight)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
            if listening {
                IslandSendButton { center.stopCapture() }
            }
        }
        .frame(minHeight: IslandMetrics.sendDiameter)
        .padding(.top, DesignTokens.Space.stackLarge)
    }

    // MARK: - VoiceOver

    /// The status as words, said when it appears or changes (as the earlier notice did).
    private func announce(_ content: Content) {
        switch content {
        case .waiting: announce(Self.listeningLabel)
        case .hearing(let heard): announce(heard)
        case .transcribing(let heard): announce(heard.isEmpty ? "Transcribing…" : heard)
        case .message(let text): announce(text)
        case .picker(_, let note): announce(note.map { "\($0) Which agent?" } ?? "Which agent?")
        }
    }

    private func announce(_ text: String) {
        AccessibilityNotification.Announcement(text).post()
    }
}

/// The island's own geometry: the hardware island's proportions and the card's insets from the
/// approved mockup. Every other gap and size is a token.
private enum IslandMetrics {
    /// The hardware island's height, and so the waiting pill's.
    static let compactHeight = CGFloat(DynamicIslandGeometry.islandHeight)
    static let compactLeading: CGFloat = 9
    static let compactTrailing: CGFloat = 7
    /// Four bars, 3 pt wide with 2 pt gaps (`VoiceWaveformStrip.drawBars`), 16 pt tall.
    static let compactWaveformWidth: CGFloat = 18
    static let compactWaveformHeight: CGFloat = 16
    static let compactTimerSize: CGFloat = 11
    /// The card's header row: as tall as the island plus the 2 pt the card starts above it, so
    /// its content is level with the island.
    static let headerHeight: CGFloat = 41
    static let sidePadding: CGFloat = 22
    static let bottomPadding: CGFloat = 18
    static let timerSize: CGFloat = 12
    static let transcriptSize: CGFloat = 17
    static let waveformHeight: CGFloat = 22
    static let spinner: CGFloat = 12
    static let spinnerStroke: CGFloat = 1.5
    /// The send button: a large control's height (`CapsuleSize.large`).
    static let sendDiameter = DesignTokens.Size.control + DesignTokens.Space.stackMedium
    /// The header's close button: a compact control's height (`CapsuleSize.compact`), so it fits
    /// the island's ear beside the timer.
    static let closeDiameter = DesignTokens.Size.control - DesignTokens.Space.stackMedium
    static let sendGlyph: CGFloat = 18
    static let closeGlyph: CGFloat = 12
    /// One picker row.
    static let choiceHeight: CGFloat = 52
    static let chevronSize: CGFloat = 12
}

/// The black shape, and while hearing a soft `brand` glow that follows the voice (as
/// `VoiceGlowBorder` does): a live meter, not a panel shadow. Its own view, so the level redraws
/// only the glow. Never under Reduce Motion.
private struct IslandGlow<S: Shape>: View {
    let shape: S
    let glowing: Bool
    @Environment(VoiceLevelMeter.self) private var meter: VoiceLevelMeter?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let lit = glowing && !reduceMotion && AppMotion.allowed
        let level = lit ? (meter?.level ?? 0) : 0
        shape.fill(Palette.island)
            .shadow(color: Palette.brand.opacity(lit ? 0.12 + 0.35 * level : 0), radius: 8 + 24 * level)
            .accessibilityHidden(true)
    }
}

/// The one round `brand` button that finishes a listening capture ("Done").
private struct IslandSendButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.up")
                .font(.system(size: IslandMetrics.sendGlyph, weight: .semibold))
                .foregroundStyle(Palette.onAccent)
                .frame(width: IslandMetrics.sendDiameter, height: IslandMetrics.sendDiameter)
                .background(Circle().fill(Palette.brand))
                .contentShape(Circle())
        }
        .buttonStyle(ComposerIconButtonStyle())
        .accessibilityLabel("Done")
        .accessibilityIdentifier("voice-command-done")
    }
}

/// The small round close button in the island's header ("Cancel"). Touchable over 44 pt.
private struct IslandCloseButton: View {
    let identifier: String
    let action: () -> Void

    var body: some View {
        let outset = max(0, (44 - IslandMetrics.closeDiameter) / 2)
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: IslandMetrics.closeGlyph, weight: .semibold))
                .foregroundStyle(Palette.textDim)
                .frame(width: IslandMetrics.closeDiameter, height: IslandMetrics.closeDiameter)
                .background(Circle().fill(Palette.surfaceRaised))
                .contentShape(.interaction, TouchTarget(dx: outset, dy: outset))
        }
        .buttonStyle(ComposerIconButtonStyle())
        .accessibilityLabel("Cancel")
        .accessibilityIdentifier(identifier)
    }
}

/// The recording dot: `died` red, breathing like the composer's (`VoiceWaveformStrip`).
private struct RecordingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let paused = reduceMotion || !AppMotion.allowed
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: paused)) { timeline in
            let seconds = timeline.date.timeIntervalSinceReferenceDate
            Circle()
                .fill(Palette.died)
                .frame(width: DesignTokens.Size.statusDot, height: DesignTokens.Size.statusDot)
                .opacity(paused ? 1 : 0.65 + 0.35 * cos(seconds * .pi / 0.6))
        }
        .accessibilityHidden(true)
    }
}

/// `text.microLabel`: IBM Plex Mono 11/600, uppercase, tracked, `textFaint`.
private struct IslandMicroLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text.uppercased())
            .font(Typography.machine(DesignTokens.Text.MicroLabel.size, DesignTokens.Text.MicroLabel.weight))
            .tracking(DesignTokens.Text.MicroLabel.tracking)
            .foregroundStyle(Palette.textFaint)
            .lineLimit(1)
    }
}

/// Time since the capture started; held at `stoppedAt` once it stops listening.
private struct IslandTimer: View {
    let size: CGFloat
    let stoppedAt: Date?
    @Environment(VoiceLevelMeter.self) private var meter: VoiceLevelMeter?

    var body: some View {
        if let start = meter?.startedAt {
            Group {
                if let stoppedAt, stoppedAt >= start {
                    Text(timerInterval: start...stoppedAt, pauseTime: stoppedAt, countsDown: false)
                } else {
                    Text(timerInterval: start...Date.distantFuture, countsDown: false)
                }
            }
            .font(.system(size: size, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(Palette.textFaint)
            .fixedSize()
        }
    }
}

/// The input level as bars (`VoiceWaveformStrip.drawBars`): the newest on the right, gliding
/// between 30 Hz samples. `flat` is the strip at rest while the words are transcribed.
private struct IslandWaveform: View {
    enum Bars { case compact, strip, flat }
    let bars: Bars
    @Environment(VoiceLevelMeter.self) private var meter: VoiceLevelMeter?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let rest = [CGFloat](repeating: 0, count: VoiceLevelMeter.historyLength)

    var body: some View {
        let paused = reduceMotion || !AppMotion.allowed || bars == .flat
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: paused)) { timeline in
            Canvas(opaque: false, rendersAsynchronously: false) { context, size in
                if bars == .flat {
                    VoiceWaveformStrip.drawBars(Self.rest, in: context, size: size)
                    return
                }
                let progress: CGFloat
                if !paused, let lastSample = meter?.lastSampleAt, lastSample > .distantPast {
                    let elapsed = timeline.date.timeIntervalSince(lastSample)
                    progress = CGFloat(min(1, max(0, elapsed / VoiceLevelMeter.sampleInterval)))
                } else {
                    progress = 0
                }
                // The pill's four bars hold still between samples: a glide that small reads as jitter.
                VoiceWaveformStrip.drawBars(meter?.history ?? [], in: context, size: size,
                                            slideProgress: bars == .compact ? 0 : progress)
            }
        }
        .accessibilityHidden(true)
    }
}

/// "Which agent is “…”?": one row per candidate (avatar, name, machine, chevron), and the header's
/// close button; picking runs the command for it.
private struct VoiceIslandPicker: View {
    let picker: VoiceCommandPicker
    let note: String?
    @ObservedObject var center: VoiceCommandCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                IslandMicroLabel("Which agent?")
                Spacer(minLength: 0)
                IslandCloseButton(identifier: "voice-command-picker-cancel") { center.dismissNotice() }
            }
            .frame(height: IslandMetrics.headerHeight)
            Text(picker.heard.isEmpty ? "Which agent?" : "Which agent is \u{201C}\(picker.heard)\u{201D}?")
                .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                .foregroundStyle(Palette.text)
                .lineLimit(2)
                .padding(.top, DesignTokens.Space.stackLarge)
                .padding(.bottom, DesignTokens.Space.stackMedium)
                .accessibilityIdentifier("voice-command-picker-title")
            if let note {
                Text(note)
                    .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, DesignTokens.Space.stackMedium)
                    .accessibilityIdentifier("voice-command-picker-note")
            }
            ForEach(picker.choices, id: \.self) { choice in
                row(choice)
            }
        }
    }

    private func row(_ choice: VoiceCommandChoice) -> some View {
        let agent = choice.match.agent
        let info = center.rosterAgent(for: agent)
        let machine = Self.machine(of: info, scopeHost: center.scope?.host)
        return Button { center.choose(choice) } label: {
            HStack(spacing: DesignTokens.Space.avatarGap) {
                // The needs-you pill's avatar size: the one 32 pt avatar.
                AgentAvatarView(agent: info, name: agent.name, size: DesignTokens.Size.needsYouAvatar)
                VStack(alignment: .leading, spacing: 0) {
                    Text(agent.name)
                        .font(.system(size: DesignTokens.Text.RowNamePhone.size * Typography.scale,
                                      weight: DesignTokens.Text.RowNamePhone.weight))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    if !machine.isEmpty {
                        Text(machine)
                            .font(Typography.machine(DesignTokens.Text.CardSubtitle.size,
                                                     DesignTokens.Text.CardSubtitle.weight))
                            .foregroundStyle(Palette.textFaint)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: IslandMetrics.chevronSize, weight: .semibold))
                    .foregroundStyle(Palette.textFaint)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: IslandMetrics.choiceHeight)
            .overlay(alignment: .top) {
                Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(machine.isEmpty ? agent.name : "\(agent.name), \(machine)")
        .accessibilityIdentifier("voice-command-choice-\(agent.name)")
    }

    /// The machine an agent runs on: a federated agent's peer, else the connected host without
    /// its port and session (`SessionChoice.storeKey`).
    static func machine(of info: AgentInfo?, scopeHost: String?) -> String {
        if let label = info?.machineLabel, !label.isEmpty { return label }
        if let id = info?.machineID, !id.isEmpty { return id }
        guard var host = scopeHost?.split(separator: "#", maxSplits: 1).first.map(String.init) else { return "" }
        if let colon = host.lastIndex(of: ":"), host[host.index(after: colon)...].allSatisfy(\.isNumber) {
            host = String(host[..<colon])
        }
        return host
    }
}
