import SwiftUI
import HerdrKit

// Design tokens for herdr mobile, taken from the Claude Design kit
// (herdr mobile.dc.html + DESIGN-BRIEF.md). The brief's rules are load-bearing:
// deep desaturated navy ground (never black); colour is MEANING, not decoration
// (amber = waiting on you, red = died, blue = working, green = done); monospace is
// the MACHINE voice, a proportional sans is the APP voice.
//
// Fonts: Geist (app voice) + IBM Plex Mono (machine voice) — the families the Claude
// Design is set in — are bundled under App/Fonts/ and registered via UIAppFonts.
// Typography addresses them by PostScript name, so call sites never touch Font directly.
//
// The values live in design/tokens.json, shared with Herdrup Desktop, and reach Swift as
// `DesignTokens` (App/Generated/DesignTokens.swift, written by Tools/tokens/generate.py).
// Change a colour or a font there, never here.

enum Palette {
    // Named for the Claude Design token table (herdr mobile.dc.html). Each token is a
    // ROLE, not just a colour: the app floats on `ground`; the terminal is its own
    // darker `groundMachine`, one shade under; surfaces sit above the ground; rules
    // divide them. (The earlier build shifted these — app ground was the terminal's
    // near-black and every surface was one step off; this restores the spec.)
    private typealias Dark = DesignTokens.Color.Dark
    private typealias Status = DesignTokens.Status

    static let ground = Color(hex: Dark.ground)                 // app ground — deep desaturated indigo, NEVER black
    static let groundMachine = Color(hex: Dark.groundMachine)   // terminal ONLY — its own ground, one shade under
    static let surface = Color(hex: Dark.surface)               // cards, fields, rows
    static let card = surface                                   // a card IS a surface (alias, kept for call sites)
    static let surfaceRaised = Color(hex: Dark.surfaceRaised)   // active tab, pressed state, key panel
    static let hairline = Color(hex: Dark.hairline)             // rule — hairline around a surface
    static let hairlineQuiet = Color(hex: Dark.hairlineQuiet)   // rule-quiet — section rules and dividers

    // Text tiers (ink).
    static let text = Color(hex: Dark.text)                     // ink — what matters
    static let textDim = Color(hex: Dark.textDim)               // ink-second — supporting text, terminal body
    static let textFaint = Color(hex: Dark.textFaint)           // ink-third — machine metadata, ages, folder names

    // `brand` (violet) is the ONE accent: the primary button's fill, a switch that is on,
    // a focused field's edge, a progress bar. Nothing else is coloured but status.
    static let brand = Color(hex: Dark.brand)
    /// Text and glyphs ON a coloured fill (Gram's violet bubble, its send button, the selected
    /// conversation row, an agent avatar's gradient): pure white (spec #FFFFFF).
    static let onAccent = Color(hex: Dark.onAccent)
    /// Secondary text on the same fills (a selected row's preview and time): white at 82 %.
    static let onAccentDim = onAccent.opacity(Dark.onAccentDimOpacity)
    /// Hover and pressed fill of a ghost control (an icon button, a menu row).
    static let highlight = Color(hex: Dark.highlight)
    /// The dim layer under a modal panel: `groundMachine` ink at its token opacity.
    static let scrim = Color(hex: Dark.scrim).opacity(Dark.scrimOpacity)
    /// The lighter dim over the pane while the overlay sidebar is out (Messages dims its
    /// conversation to about half under the floating list).
    static let sidebarScrim = Color(hex: Dark.scrim).opacity(Dark.sidebarScrimOpacity)
    /// Pure black, ONLY for the voice-command island (`VoiceIslandHUD`): it grows out of the
    /// Dynamic Island and must merge with the hardware. Never a ground or a surface.
    static let island = Color(hex: Dark.island)

    // Status = meaning. The ONLY palette that carries colour.
    static let waiting = Color(hex: Status.waiting)             // amber — an agent is asking you
    static let died = Color(hex: Status.died)                   // red — exited / crashed
    static let working = Color(hex: Status.working)             // blue — running
    static let done = Color(hex: Status.done)                   // green — finished

    // Chart series palette (monochrome violet/indigo scale from design/tokens.json).
    static let chartSeries: [Color] = DesignTokens.Chart.series.map { Color(hex: $0) }
    static let chartQuietBar = Color(hex: DesignTokens.Chart.quietBar)

    /// Colour for chart series index `index`: reuses the four-step palette at lower strength
    /// for series 4+ (SPEC-charts.md).
    static func chartSeriesColor(at index: Int) -> Color {
        let base = chartSeries[index % chartSeries.count]
        return index < chartSeries.count ? base : base.opacity(0.55)
    }
}

/// Type roles. The contrast encodes WHO is speaking (brief §6). Both families are
/// bundled (App/Fonts/) and addressed by PostScript name. Sizes are FIXED
/// (`fixedSize:`) — the prior build used `.system(size:)`, which does NOT scale with
/// Dynamic Type, and the layout relies on hard-coded frame heights (e.g. the reserved
/// subtitle line, the terminal keycaps) that would clip if type scaled. Keeping the
/// fixed contract avoids that regression; a Dynamic-Type pass is its own later audit.
/// A requested weight maps to the nearest of the four bundled cuts (400/500/600/700).
enum Typography {
    /// User text-size multiplier (1.0 = default). Set at the app root from the
    /// "Text size" setting; the three members below multiply their point size by
    /// it, so ALL app chrome scales together with no call-site changes. The
    /// terminal has its own font control and does not go through `Typography`.
    static var scale: CGFloat = 1

    /// App voice — Geist (screen titles, names, buttons, labels).
    static func app(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .custom(geistName(weight), fixedSize: size * scale)
    }
    /// Machine voice — IBM Plex Mono (terminal, pane ids, status words, counts, keys).
    static func machine(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .custom(plexMonoName(weight), fixedSize: size * scale)
    }
    /// Uppercase micro-label for section headers (machine voice, semibold).
    /// Computed (not a `let`) so it also honors `scale`.
    static var microLabel: Font {
        .custom(DesignTokens.TypeRole.MicroLabel.postscript,
                fixedSize: CGFloat(DesignTokens.TypeRole.MicroLabel.size) * scale)
    }

    // Nearest bundled cut → its exact PostScript name. IBM Plex Mono's are irregular
    // (Regular is bare "IBMPlexMono"; Medium/SemiBold are abbreviated "-Medm"/"-SmBld").
    static func geistName(_ w: Font.Weight) -> String {
        typealias Faces = DesignTokens.Font.App.Faces
        switch w {
        case .medium: return Faces.Medium.postscript
        case .semibold: return Faces.Semibold.postscript
        case .bold, .heavy, .black: return Faces.Bold.postscript
        default: return Faces.Regular.postscript
        }
    }
    static func plexMonoName(_ w: Font.Weight) -> String {
        typealias Faces = DesignTokens.Font.Machine.Faces
        switch w {
        case .medium: return Faces.Medium.postscript
        case .semibold: return Faces.Semibold.postscript
        case .bold, .heavy, .black: return Faces.Bold.postscript
        default: return Faces.Regular.postscript
        }
    }
}

/// The VISUAL half of the status story. The CLASSIFICATION — which agent belongs
/// in which section, fail-closed, stopped-from-liveness, unknowns surfaced — is
/// HerdrKit's `AgentGroup` (Sources/HerdrKit/AgentList.swift), which is unit
/// tested on Linux. This is only the colour + heading each group renders as, so
/// the meaning and its picture cannot drift out of one file.
///
/// Colour = meaning (brief): amber = wants a look (blocked OR uninterpretable),
/// red = the pane is gone, blue = working, faint = idle. `.unrecognised` is amber
/// on purpose — "this build cannot read it" is nearer to needs-attention than to
/// nothing-to-do, the same reasoning that sorts it high.
extension AgentGroup {
    var color: Color {
        switch self {
        case .needsYou: return Color(hex: DesignTokens.Group.needsYou)
        case .stopped: return Color(hex: DesignTokens.Group.stopped)
        case .unrecognised: return Color(hex: DesignTokens.Group.unrecognised)
        case .working: return Color(hex: DesignTokens.Group.working)
        case .idle: return Color(hex: DesignTokens.Group.idle)
        }
    }

    /// Uppercase micro-label heading, from the model's own label.
    var sectionTitle: String { label.uppercased() }

    /// The label in sentence case ("Needs you", "Working"): the agent header's status line.
    var sentenceLabel: String { label.prefix(1).uppercased() + label.dropFirst() }
}

/// A subtle gradient carrying agent identity — the one place colour is allowed to
/// be decorative (brief §5, from the Termius reference). Keyed by agent kind.
enum AgentIdentity {
    static func gradient(for agent: String?) -> LinearGradient {
        linear(stops(for: agent))
    }

    /// The gradient's colours, top-leading first.
    static func stops(for agent: String?) -> [UInt32] {
        switch (agent ?? "").lowercased() {
        case let s where s.contains("claude"): return DesignTokens.AgentGradient.claude   // magenta
        case let s where s.contains("codex"):  return DesignTokens.AgentGradient.codex    // orange
        case let s where s.contains("gemini"): return DesignTokens.AgentGradient.gemini   // indigo (kept off the working blue)
        default:                                 return DesignTokens.AgentGradient.default  // violet
        }
    }

    private static func linear(_ stops: [UInt32]) -> LinearGradient {
        LinearGradient(colors: stops.map { Color(hex: $0) },
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// One glyph for the identity chip. Distinct per kind so two same-coloured
    /// icons never collide on a bare first letter (claude/codex both → "C").
    /// The marks echo each vendor: Claude's spoked asterisk, a plain C for codex.
    static func glyph(for agent: String?) -> String {
        switch (agent ?? "").lowercased() {
        // U+2731 HEAVY ASTERISK, NOT U+2733: the eight-spoked asterisk has an
        // emoji-presentation variant that iOS renders as a green emoji, ignoring
        // the white foreground. U+2731 has no emoji form, so it stays white.
        case let s where s.contains("claude"): return "\u{2731}"   // ✱
        case let s where s.contains("codex"):  return "C"
        case let s where s.contains("gemini"): return "\u{2726}"   // ✦ four-pointed star
        default:
            // First letter, but never an empty tile: an empty or whitespace kind
            // falls back to "?" like a nil one. (Two kinds sharing a first letter
            // still differ by gradient colour; a blank tile differs from nothing.)
            let first = String((agent ?? "").trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
            return first.isEmpty ? "?" : first
        }
    }

    static func glyph(forName name: String) -> String {
        AgentPresentation.initial(for: name)
    }

    static func gradient(forName name: String) -> LinearGradient {
        linear(stops(forName: name))
    }

    /// The colours for a name's stable colour index, top-leading first.
    static func stops(forName name: String) -> [UInt32] {
        switch AgentPresentation.colorIndex(for: name) {
        case 0: return DesignTokens.AgentGradient.default
        case 1: return DesignTokens.AgentGradient.claude
        case 2: return DesignTokens.AgentGradient.codex
        default: return DesignTokens.AgentGradient.gemini
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1)
    }
}

private struct StatusMotionKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// Whether `TurningRing` and `ActivitySpinner` may move. False where they stay built but are
    /// not on screen: a kept-alive pane behind another tab or pane, a roster the pane covers.
    /// A repeating animation nobody can see still drives SwiftUI's display link every frame
    /// (#427: an idle Mac app at 66% CPU).
    var statusMotion: Bool {
        get { self[StatusMotionKey.self] }
        set { self[StatusMotionKey.self] = newValue }
    }
}

/// The one activity indicator (owner-approved component redesign): a quarter arc in the
/// foreground colour turning on a faint track of the same colour, `Size.icon` across with a
/// `Size.focusRing` stroke by default; herdrup-desktop draws the same (`.spinner`).
///
/// With a `label` it is a status VoiceOver reads ("Loading messages"); without one it is
/// decoration beside words that already say what is happening, and hidden. Reduce Motion
/// slows the turn (`period`) and never stops it: a still ring would read as "stuck". It holds
/// still while `statusMotion` is off (built but not on screen) and in UI tests run with
/// animations off (a turn that never ends would hold up XCUITest's idle wait).
struct Spinner: View {
    var label: String? = nil
    var diameter: CGFloat = DesignTokens.Size.icon
    var lineWidth: CGFloat = DesignTokens.Size.focusRing

    /// Whether the ring turns: only on screen, and not in UI tests that hold motion still.
    nonisolated static func turns(statusMotion: Bool, testsHoldStill: Bool) -> Bool {
        statusMotion && !testsHoldStill
    }

    /// Seconds per turn: 0.8, or 2.4 under Reduce Motion (desktop's `--motion-reduced` pace).
    nonisolated static func period(reduceMotion: Bool) -> Double {
        reduceMotion ? 2.4 : 0.8
    }

    var body: some View {
        let ring = SpinnerRing(diameter: diameter, lineWidth: lineWidth)
        if let label {
            ring.accessibilityElement().accessibilityLabel(label)
        } else {
            ring.accessibilityHidden(true)
        }
    }
}

/// `Spinner`'s drawing and motion, without its accessibility: the status shapes below add
/// their own (their call sites name them).
private struct SpinnerRing: View {
    var diameter: CGFloat
    var lineWidth: CGFloat
    @Environment(\.statusMotion) private var statusMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The track: desktop's 25 % of the arc's colour.
    private static let trackOpacity = 0.25

    var body: some View {
        let ring = ZStack {
            Circle().stroke(lineWidth: lineWidth).opacity(Self.trackOpacity)
            Circle().trim(from: 0, to: 0.25)
                .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
        }
        .padding(lineWidth / 2)
        .frame(width: diameter, height: diameter)
        // Stopping means removing the motion: a repeatForever animation keeps running
        // after its value is set back without one. Each start is a new `Spinning`, fresh
        // state; a new pace (Reduce Motion switched) is a new identity, so a new start.
        if Spinner.turns(statusMotion: statusMotion, testsHoldStill: UITestMotion.off) {
            let period = Spinner.period(reduceMotion: reduceMotion)
            ring.modifier(Spinning(period: period)).id(period)
        } else {
            ring
        }
    }
}

/// The "working" status shape: the `Spinner` ring in a status colour (the working blue on an
/// agent's avatar badge). Plain loading uses `Spinner` in the text colour, never this.
struct TurningRing: View {
    var color: Color
    var diameter: CGFloat = 13
    var lineWidth: CGFloat = 1.6
    var body: some View {
        SpinnerRing(diameter: diameter, lineWidth: lineWidth)
            .foregroundStyle(color)
        #if DEBUG
        .modifier(StatusShapeID(id: "status-ring"))
        #endif
    }
}

private struct Spinning: ViewModifier {
    var period: Double
    @State private var spin = false
    func body(content: Content) -> some View {
        content
            .animation(spin ? Animation.linear(duration: period).repeatForever(autoreverses: false) : nil) {
                $0.rotationEffect(.degrees(spin ? 360 : 0))
            }
            .geometryGroup()
            .onAppear { StatusMotion.start { spin = true } }
            #if DEBUG
            .modifier(StatusMotionTally())
            #endif
    }
}

/// The status badge on a Messages-style agent row's avatar (#352). Status is SHAPE +
/// colour, never colour alone — desaturate the screen and it still sorts: ! in a circle
/// waits, × in a rounded SQUARE stopped, a turning ring works. An unreachable remote
/// agent's status is a stale last-known value, so it shows a muted offline square (gone,
/// not live), never a live badge. Idle has no badge.
enum AgentAvatarBadge: Equatable, Hashable {
    case waiting, stopped, unrecognised, working, offline, none

    init(_ group: AgentGroup) {
        switch group {
        case .needsYou: self = .waiting
        case .stopped: self = .stopped
        case .unrecognised: self = .unrecognised
        case .working: self = .working
        case .idle: self = .none
        }
    }
}

/// The round avatar of a Messages-style agent row: the agent's picture (`AgentAvatarView`:
/// its photo or mascot, its initial tile by default, herdrup#538), with the status as a 22 pt badge on
/// its lower-right edge, ringed with the ground colour. The owner's roster and a guest's
/// shared-agent list draw the same avatar.
struct AgentAvatar: View {
    let name: String
    let badge: AgentAvatarBadge
    /// What VoiceOver reads for the badge: the status is colour + shape, so it is named.
    let badgeLabel: String
    var diameter: CGFloat = DesignTokens.Size.avatarPhone
    /// The fallback circle's initial size (an unknown mascot id or a missing asset).
    var glyphSize: CGFloat = DesignTokens.Size.avatarGlyphPhone
    /// The agent whose picture this is; nil draws the default.
    var info: AgentInfo? = nil
    /// The photo sheet's crop preview, shown instead of the agent's current picture.
    var preview: UIImage? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if let preview {
                Image(uiImage: preview).resizable().interpolation(.high)
                    .frame(width: diameter, height: diameter)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
            } else {
                AgentAvatarView(agent: info, name: name, size: diameter, glyphSize: glyphSize)
            }
            ZStack {
                if badge != .none {
                    badgeView
                        .id(badge)
                        .transition(AppMotion.badgeTransition(reduceMotion: reduceMotion))
                        .accessibilityLabel(Text(badgeLabel))
                }
            }
            .offset(x: DesignTokens.Size.statusBadgeOffset, y: DesignTokens.Size.statusBadgeOffset)
            .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: badge)
        }
    }

    @ViewBuilder
    private var badgeView: some View {
        switch badge {
        case .waiting: glyph("exclamationmark", Palette.waiting, square: false)
        case .unrecognised: glyph("questionmark", Palette.waiting, square: false)
        case .stopped: glyph("xmark", Palette.died, square: true)
        case .offline: glyph("wifi.slash", Palette.surfaceRaised, square: true, ink: Palette.textDim)
        case .working:
            TurningRing(color: Palette.working, diameter: 12, lineWidth: 2)
                .frame(width: DesignTokens.Size.statusBadge, height: DesignTokens.Size.statusBadge)
                .background(Circle().fill(Palette.ground))
                .overlay(Circle().stroke(Palette.ground, lineWidth: DesignTokens.Size.statusBadgeStroke))
        case .none:
            EmptyView()
        }
    }

    private func glyph(_ system: String, _ fill: Color, square: Bool, ink: Color = Palette.ground) -> some View {
        let shape = RoundedRectangle(cornerRadius: square ? DesignTokens.Radius.badgeSquare : 11)
        return Image(systemName: system)
            .font(.system(size: 10, weight: .heavy)).foregroundStyle(ink)
            .frame(width: DesignTokens.Size.statusBadge, height: DesignTokens.Size.statusBadge)
            .background(shape.fill(fill))
            .overlay(shape.stroke(Palette.ground, lineWidth: DesignTokens.Size.statusBadgeStroke))
    }
}

/// The in-progress mark in the working blue: the `Spinner` ring beside "Working" in the agent's
/// header (`titleBlock`), on a guest's status pill (`GuestStatusPill`), in the topic rows and
/// the topic's header (`TopicStatusText`), 11 pt, and in the Topics switch notice
/// (`TopicsSwitchBanner`), 12 pt. It turns, slows and holds still as `Spinner` does.
struct ActivitySpinner: View {
    var diameter: CGFloat = 11

    var body: some View {
        SpinnerRing(diameter: diameter, lineWidth: DesignTokens.Size.focusRing)
            .foregroundStyle(Palette.working)
        #if DEBUG
        .modifier(StatusShapeID(id: "status-spinner"))
        #endif
    }
}

/// Activity spinner + count for running background work (option D): 11 pt working-blue
/// spinner paired with a dim monospaced count, exposed as one accessible element.
/// Shared across idle agent rows, the Idle disclosure row, and agent folder rows.
struct BackgroundWorkMark: View {
    let count: Int
    let sidebar: Bool
    var spacing: CGFloat = 4
    let accessibilityLabel: String
    let identifier: String

    var body: some View {
        HStack(spacing: spacing) {
            ActivitySpinner()
                .accessibilityHidden(true)
            Text("\(count)")
                .font(Typography.app(sidebar ? DesignTokens.Text.RowAge.size : DesignTokens.Text.RowAgePhone.size))
                .foregroundStyle(Palette.textDim)
                .monospacedDigit()
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(identifier)
    }
}

private enum StatusMotion {
    /// Starts a status shape's repeating animation once the update that showed it is over.
    /// Started inside that update, the one coming back with a tab switch (Agents → Gram →
    /// Agents) never ran: the ring sat still (build 203).
    ///
    /// The change itself carries no animation. Under `withAnimation` the repeat also took every
    /// layout move of the same update: a ring that started while the window changed size left
    /// the composer and the sidebar's section bar sliding in from below every 0.8 s, forever.
    /// So each shape animates its own effect (`animation(_:body:)`), in its own geometry group.
    static func start(_ change: @escaping () -> Void) {
        DispatchQueue.main.async(execute: change)
    }
}

#if DEBUG
/// For the UI tests: how many status shapes are moving right now (a `Spinning`, a pulse or a
/// progress sweep is in the view tree), so a test can hold a screen to "nothing hidden
/// animates" (`status-motion`). Whether a shown shape really moves, the tests see on screen.
@MainActor
enum StatusMotionCount {
    fileprivate(set) static var count = 0
}

private struct StatusMotionTally: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onAppear { StatusMotionCount.count += 1 }
            .onDisappear { StatusMotionCount.count -= 1 }
    }
}

/// For the UI tests, in the screenshot mock only: the status shape as an element of its own,
/// so a test can photograph it and see whether it moves. The label is left to the call site.
private struct StatusShapeID: ViewModifier {
    let id: String
    func body(content: Content) -> some View {
        if ScreenshotMock.mode != nil {
            content.accessibilityElement().accessibilityIdentifier(id)
        } else {
            content
        }
    }
}

/// The `status-motion` probe: `StatusMotionCount.count` as its label, polled. Its own view and
/// state, so the poll re-renders this probe alone.
struct StatusMotionProbe: View {
    @State private var count = 0

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .accessibilityElement()
            .accessibilityIdentifier("status-motion")
            .accessibilityLabel("\(count)")
            .allowsHitTesting(false)
            .task {
                while !Task.isCancelled {
                    if StatusMotionCount.count != count { count = StatusMotionCount.count }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
    }
}
#endif

// MARK: - Buttons

/// The one button (owner-approved component redesign; herdrup-desktop `src/buttons.css`): every
/// labelled button and text action is a rounded rectangle (`Radius.tile`), weight 600, in three
/// heights from `Size.control`: regular 36 pt / 14, large 44 pt / 15 (a sheet's or dialog's
/// actions), compact 28 pt / 14 (an action in a line of text or a dense bar). The variant changes
/// the fill, never the shape. The names still say "capsule", the shape before the redesign, so
/// the call sites stay as they are.
///
/// Icon-only buttons are squares (`CircleIconButtonStyle`). List rows, menu items, cards, inputs
/// and the segments of a segmented control draw their own shapes; system menus, alerts and
/// confirmation dialogs are drawn by iOS, and their `role: .destructive` red is iOS's. Our own
/// buttons are never red: a destructive confirmation is a `filled` button whose label names the
/// verb ("Remove share"). Hover is the iPadOS pointer's own highlight.
enum CapsuleVariant {
    /// Violet `brand` fill, `onAccent` label: the place's main action (Start, Create, Approve).
    case filled
    /// Raised fill, hairline, ink label: the default.
    case secondary
    /// Ghost: no fill or edge, a dim label that brightens while held (Copy, Dismiss, Back).
    case plain
    /// A `brand` label and no fill: a link-weight action.
    case text

    /// The label's ink.
    func ink(_ state: CapsuleState) -> Color {
        if state == .disabled { return Palette.textFaint }
        switch self {
        case .filled: return Palette.onAccent
        case .secondary: return Palette.text
        case .plain: return state == .pressed ? Palette.text : Palette.textDim
        case .text: return Palette.brand
        }
    }

    func fill(_ state: CapsuleState) -> Color {
        switch (self, state) {
        case (.filled, .disabled), (.secondary, .disabled): return Palette.surface
        case (.filled, _): return Palette.brand
        case (.secondary, .pressed), (.plain, .pressed): return Palette.surface
        case (.secondary, _): return Palette.surfaceRaised
        case (.text, .pressed): return Palette.highlight
        case (.plain, _), (.text, _): return .clear
        }
    }

    /// The 1 pt edge; clear where the variant has none.
    func edge(_ state: CapsuleState) -> Color {
        switch (self, state) {
        case (.filled, .disabled), (.secondary, .disabled): return Palette.hairlineQuiet
        case (.secondary, _): return Palette.hairline
        case (.filled, _), (.plain, _), (.text, _): return .clear
        }
    }

    /// Held, the filled and text buttons dim to the `onAccentDim` opacity; the others change
    /// their fill instead.
    func opacity(_ state: CapsuleState) -> Double {
        switch (self, state) {
        case (.filled, .pressed), (.text, .pressed): return DesignTokens.Color.Dark.onAccentDimOpacity
        default: return 1
        }
    }
}

/// How a button is drawn: at rest, held down, or unusable (disabled, or busy).
enum CapsuleState {
    case rest, pressed, disabled
}

enum CapsuleSize {
    case compact, regular, large

    var height: CGFloat {
        switch self {
        case .compact: return DesignTokens.Size.control - DesignTokens.Space.stackMedium
        case .regular: return DesignTokens.Size.control
        case .large: return DesignTokens.Size.control + DesignTokens.Space.stackMedium
        }
    }

    var fontSize: CGFloat {
        switch self {
        case .compact, .regular: return DesignTokens.Text.PillDetail.size
        case .large: return DesignTokens.Text.PillName.size
        }
    }

    var paddingX: CGFloat {
        switch self {
        case .compact: return DesignTokens.Space.stackLarge
        case .regular: return DesignTokens.Space.rowTrail
        case .large: return DesignTokens.Space.rowLead
        }
    }
}

/// The button's look on any label: `CapsuleButtonStyle`'s body, and the label of a control whose
/// button is something larger (the install command's Copy, inside the command's card).
struct CapsuleLook: ViewModifier {
    var variant: CapsuleVariant
    var size: CapsuleSize
    var fullWidth = false
    /// A place with its own text size (the chat's) scales the button with it.
    var textScale: CGFloat = 1
    /// Held down: `CapsuleButtonStyle` passes its configuration's.
    var pressed = false
    /// Working: the disabled look, a `Spinner` before the kept label, "Loading" to VoiceOver,
    /// and no taps.
    var busy = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let height = (size.height * Typography.scale * textScale).rounded()
        let fontSize = size.fontSize * textScale
        let state: CapsuleState = (!isEnabled || busy) ? .disabled : (pressed ? .pressed : .rest)
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
        HStack(spacing: DesignTokens.Space.stackSmall) {
            if busy { Spinner(diameter: (fontSize * Typography.scale).rounded()) }
            content
        }
        .font(Typography.app(fontSize, DesignTokens.Text.PillName.weight))
        .foregroundStyle(variant.ink(state))
        .padding(.horizontal, variant == .text ? DesignTokens.Space.stackMedium : size.paddingX)
        .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: height)
        .background(shape.fill(variant.fill(state)))
        .overlay(shape.strokeBorder(variant.edge(state), lineWidth: DesignTokens.Size.hairline))
        // At least 44 pt to touch: the compact and regular buttons reach past their edges,
        // up and down only, so a neighbour in the same row never loses its taps.
        .contentShape(.interaction, TouchTarget(dy: max(0, (44 - height) / 2)))
        .contentShape(.hoverEffect, shape)
        .opacity(variant.opacity(state))
        .scaleEffect(state == .pressed && !reduceMotion && AppMotion.allowed ? 0.97 : 1)
        .animation(AppMotion.press(reduceMotion: reduceMotion), value: state == .pressed)
        .allowsHitTesting(!busy)
        .modifier(BusyValue(busy: busy))
    }
}

/// "Loading" as the value of a busy button; a button at rest keeps whatever value its call
/// site gives it.
private struct BusyValue: ViewModifier {
    let busy: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if busy {
            content.accessibilityValue(Text("Loading"))
        } else {
            content
        }
    }
}

/// A touch area: the view's frame, `dx` wider on each side and `dy` taller above and below. For
/// a control drawn smaller than 44 pt (a button, a segment) that must still be 44 pt to touch.
struct TouchTarget: Shape {
    var dx: CGFloat = 0
    var dy: CGFloat = 0
    func path(in rect: CGRect) -> Path {
        Path(rect.insetBy(dx: -dx, dy: -dy))
    }
}

struct CapsuleButtonStyle: ButtonStyle {
    var variant: CapsuleVariant = .secondary
    var size: CapsuleSize = .regular
    var fullWidth = false
    var textScale: CGFloat = 1
    var busy = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(CapsuleLook(variant: variant, size: size, fullWidth: fullWidth, textScale: textScale,
                                  pressed: configuration.isPressed, busy: busy))
    }
}

extension ButtonStyle where Self == CapsuleButtonStyle {
    /// `.buttonStyle(.capsule(.filled, .large))`: the one button, see `CapsuleVariant`.
    ///
    /// `busy` draws the working state, but a style cannot stop VoiceOver or a keyboard from
    /// activating the button: pair it with `.disabled(busy)` or a guard in the action.
    static func capsule(_ variant: CapsuleVariant = .secondary, _ size: CapsuleSize = .regular,
                        fullWidth: Bool = false, textScale: CGFloat = 1,
                        busy: Bool = false) -> CapsuleButtonStyle {
        CapsuleButtonStyle(variant: variant, size: size, fullWidth: fullWidth, textScale: textScale, busy: busy)
    }
}

/// An icon-only button: a square `diameter` on a side (`Size.control` by default; the name is
/// from when it was a circle) at `Radius.tile`, the glyph at `Size.icon` for that side. The
/// ghost (`plain`, the default) has no fill at rest, `highlight` behind it while held, and the
/// iPadOS pointer's highlight on hover; `secondary` is the raised square with a hairline.
/// Touchable over at least 44 pt. The glyph's own `.font` and `.foregroundStyle`, when it sets
/// them, win over the style's. Name it: `.accessibilityLabel(label)` and `.help(label)`.
struct CircleIconButtonStyle: ButtonStyle {
    var variant: CapsuleVariant = .plain
    var diameter: CGFloat = DesignTokens.Size.control

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(IconLook(variant: variant, side: diameter, pressed: configuration.isPressed))
    }
}

private struct IconLook: ViewModifier {
    var variant: CapsuleVariant
    var side: CGFloat
    var pressed: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let size = (side * Typography.scale).rounded()
        let outset = max(0, (44 - size) / 2)
        let state: CapsuleState = !isEnabled ? .disabled : (pressed ? .pressed : .rest)
        let fill = variant == .plain && state == .pressed ? Palette.highlight : variant.fill(state)
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
        content
            .font(.system(size: (DesignTokens.Size.icon * size / DesignTokens.Size.control).rounded(),
                          weight: .medium))
            .foregroundStyle(variant.ink(state))
            .frame(width: size, height: size)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(variant.edge(state), lineWidth: DesignTokens.Size.hairline))
            .contentShape(.interaction, TouchTarget(dx: outset, dy: outset))
            .contentShape(.hoverEffect, shape)
            .hoverEffect(.highlight)
            .opacity(variant.opacity(state))
            .scaleEffect(state == .pressed && !reduceMotion && AppMotion.allowed ? 0.93 : 1)
            .animation(AppMotion.press(reduceMotion: reduceMotion), value: state == .pressed)
    }
}

extension ButtonStyle where Self == CircleIconButtonStyle {
    /// `.buttonStyle(.circle())`: an icon-only button, see `CircleIconButtonStyle`.
    static func circle(_ variant: CapsuleVariant = .plain,
                       diameter: CGFloat = DesignTokens.Size.control) -> CircleIconButtonStyle {
        CircleIconButtonStyle(variant: variant, diameter: diameter)
    }
}

/// An icon button in a top bar's raised cluster (`SectionTopBar`, `PaneHeaderCapsule`): the label
/// sizes itself (`sectionBarSlot`, or the pane header's 40 × 44) and sets its own glyph; held, a
/// `highlight` fill at `Radius.group` fills the slot inside the cluster's rim. Hover is the
/// iPadOS pointer's highlight (`.hoverEffect(.highlight)` at the call site).
struct BarIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(BarIconPressLook(pressed: configuration.isPressed))
    }
}

private struct BarIconPressLook: ViewModifier {
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed && !reduceMotion && AppMotion.allowed ? 0.93 : 1)
            .background {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.group, style: .continuous)
                    .fill(Palette.highlight)
                    .padding(.vertical, DesignTokens.Space.stackTight)
                    .opacity(pressed ? 1 : 0)
            }
            .animation(AppMotion.press(reduceMotion: reduceMotion), value: pressed)
    }
}

extension ButtonStyle where Self == BarIconButtonStyle {
    /// `.buttonStyle(.barIcon)`: see `BarIconButtonStyle`.
    static var barIcon: BarIconButtonStyle { BarIconButtonStyle() }
}

// MARK: - Status, progress, loading

/// A status as a dot (`Size.statusDot`), in the status colours, the only place they fill
/// anything. Named (`label`) it is read by VoiceOver; unnamed it sits beside words that already
/// say the status, and is hidden.
struct StatusDot: View {
    enum Status {
        case idle, working, waiting, done, died

        var color: Color {
            switch self {
            case .idle: return Color(hex: DesignTokens.Group.idle)
            case .working: return Palette.working
            case .waiting: return Palette.waiting
            case .done: return Palette.done
            case .died: return Palette.died
            }
        }
    }

    let status: Status
    var label: String?
    var pulsing: Bool = false
    @Environment(\.statusMotion) private var statusMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ status: Status, label: String? = nil, pulsing: Bool = false) {
        self.status = status
        self.label = label
        self.pulsing = pulsing
    }

    var body: some View {
        let base = Circle().fill(status.color)
            .frame(width: DesignTokens.Size.statusDot, height: DesignTokens.Size.statusDot)
        let dot = Group {
            if pulsing, Pulsing.shouldPulse(statusMotion: statusMotion, reduceMotion: reduceMotion, testsHoldStill: UITestMotion.off) {
                base.modifier(Pulsing(low: 0.35))
            } else {
                base
            }
        }
        if let label {
            dot.accessibilityElement().accessibilityLabel(Text(label))
        } else {
            dot.accessibilityHidden(true)
        }
    }
}

/// A progress bar (desktop `.progress`): `Space.stackSmall` tall, a `surfaceRaised` track and a
/// `brand` fill at `Radius.badgeSquare`. `fraction` 0...1; nil while the amount is unknown, when
/// a segment slides along the track (slower under Reduce Motion, at rest where `Spinner` rests).
/// The bar draws no words: `label` and the percentage are for VoiceOver.
struct ProgressBar: View {
    let label: String
    var fraction: Double?
    @Environment(\.statusMotion) private var statusMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(label: String, fraction: Double? = nil) {
        self.label = label
        self.fraction = fraction
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.badgeSquare, style: .continuous)
        let share = fraction.map { min(max($0, 0), 1) }
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                shape.fill(Palette.surfaceRaised)
                if let share {
                    shape.fill(Palette.brand).frame(width: width * share)
                        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: share)
                } else if Spinner.turns(statusMotion: statusMotion, testsHoldStill: UITestMotion.off) {
                    let period: Double = reduceMotion ? 4 : 1.4
                    ProgressSweep(width: width, period: period).id(period)
                } else {
                    shape.fill(Palette.brand).frame(width: width * ProgressSweep.share)
                }
            }
        }
        .frame(height: DesignTokens.Space.stackSmall)
        .clipShape(shape)
        .accessibilityElement()
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(share.map { "\(Int(($0 * 100).rounded())) percent" } ?? "In progress"))
    }
}

/// The unknown-amount segment: 30 % of the track, sliding from just off its start to past its end.
private struct ProgressSweep: View {
    static let share: CGFloat = 0.3
    let width: CGFloat
    let period: Double
    @State private var along = false

    var body: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.badgeSquare, style: .continuous)
            .fill(Palette.brand)
            .frame(width: width * Self.share)
            .animation(along ? Animation.easeInOut(duration: period).repeatForever(autoreverses: false) : nil) {
                $0.offset(x: along ? width : -width * Self.share)
            }
            .geometryGroup()
            .onAppear { StatusMotion.start { along = true } }
            #if DEBUG
            .modifier(StatusMotionTally())
            #endif
    }
}

/// One placeholder shape for content still loading: `surfaceRaised` at `Radius.badgeSquare`, or a
/// disc (`circle`, an avatar's place). Always hidden from VoiceOver; put the shapes in a
/// `Skeleton`, which names what is loading. `width` nil fills the width offered.
struct SkeletonBlock: View {
    var width: CGFloat? = nil
    var height: CGFloat
    var circle = false

    var body: some View {
        Group {
            if circle {
                Circle().fill(Palette.surfaceRaised)
                    .frame(width: width ?? height, height: height)
            } else {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.badgeSquare, style: .continuous)
                    .fill(Palette.surfaceRaised)
                    .frame(width: width, height: height)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A loading region drawn as `SkeletonBlock`s: one VoiceOver element saying `label` ("Loading
/// messages"), the shapes silent. The shapes pulse together (1 → 0.55 → 1, 1.6 s); under
/// Reduce Motion, off screen (`statusMotion`) and in UI tests that hold motion still they rest,
/// still drawn.
struct Skeleton<Content: View>: View {
    let label: String
    @ViewBuilder var content: () -> Content
    @Environment(\.statusMotion) private var statusMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(label: String, @ViewBuilder content: @escaping () -> Content) {
        self.label = label
        self.content = content
    }

    nonisolated static func pulses(statusMotion: Bool, reduceMotion: Bool, testsHoldStill: Bool) -> Bool {
        Pulsing.shouldPulse(statusMotion: statusMotion, reduceMotion: reduceMotion, testsHoldStill: testsHoldStill)
    }

    var body: some View {
        Group {
            if Self.pulses(statusMotion: statusMotion, reduceMotion: reduceMotion, testsHoldStill: UITestMotion.off) {
                content().modifier(Pulsing())
            } else {
                content()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
    }
}

private struct Pulsing: ViewModifier {
    /// The dim end of the pulse, and half its cycle.
    private static let defaultLow = 0.55
    private static let half = 0.8
    let low: Double
    @State private var dim = false

    init(low: Double = Self.defaultLow) {
        self.low = low
    }

    nonisolated static func shouldPulse(statusMotion: Bool, reduceMotion: Bool, testsHoldStill: Bool) -> Bool {
        statusMotion && !reduceMotion && !testsHoldStill
    }

    func body(content: Content) -> some View {
        content
            .animation(dim ? Animation.easeInOut(duration: Self.half).repeatForever(autoreverses: true) : nil) {
                $0.opacity(dim ? low : 1)
            }
            .geometryGroup()
            .onAppear { StatusMotion.start { dim = true } }
            #if DEBUG
            .modifier(StatusMotionTally())
            #endif
    }
}

// MARK: - Switch

/// The switch (desktop `.switch`): a 40 × 22 track, `hairline` off and `brand` on, its 18 pt
/// thumb `text` off and `onAccent` on, sliding in 0.15 s (no slide under Reduce Motion);
/// disabled, a `surfaceRaised` track and a `textFaint` thumb. For a labelled row: the label
/// leads, the switch trails, and the whole row toggles. VoiceOver and UI tests meet a system
/// switch (its value "0" / "1").
struct HerdrSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: DesignTokens.Space.stackLarge) {
                configuration.label
                    .frame(maxWidth: .infinity, alignment: .leading)
                SwitchTrack(isOn: configuration.isOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}

extension ToggleStyle where Self == HerdrSwitchStyle {
    /// `.toggleStyle(.herdrSwitch)`: see `HerdrSwitchStyle`.
    static var herdrSwitch: HerdrSwitchStyle { HerdrSwitchStyle() }
}

/// The switch's drawing alone, for a row that is itself the button and only shows the state.
/// Hidden from VoiceOver: the row says on or off.
struct SwitchTrack: View {
    let isOn: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let thumb = DesignTokens.Size.check
        let inset = DesignTokens.Space.stackTight
        Capsule()
            .fill(!isEnabled ? Palette.surfaceRaised : (isOn ? Palette.brand : Palette.hairline))
            .frame(width: DesignTokens.Size.switchWidth, height: thumb + 2 * inset)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle()
                    .fill(!isEnabled ? Palette.textFaint : (isOn ? Palette.onAccent : Palette.text))
                    .frame(width: thumb, height: thumb)
                    .padding(inset)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isOn)
            .accessibilityHidden(true)
    }
}

// MARK: - Fields

extension View {
    /// The text field's look (desktop `.field`): `Size.searchField` tall, a `surface` fill and a
    /// hairline edge at `Radius.tile`, `Text.Empty` type, a `brand` caret. Focused: a `brand` edge
    /// with a 1 pt `brand` ring outside it. Invalid: a `textDim` edge, never red; the words go
    /// in `FormField`'s error line. Disabled: the `ground` fill, a quiet edge, faint ink. Pass
    /// `focused` from the caller's `@FocusState`; the system keeps its own focus halo.
    func herdrField(invalid: Bool = false, focused: Bool = false) -> some View {
        modifier(HerdrField(invalid: invalid, focused: focused))
    }
}

private struct HerdrField: ViewModifier {
    let invalid: Bool
    let focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
        let ring = isEnabled && focused
        let edge = !isEnabled ? Palette.hairlineQuiet
            : ring ? Palette.brand
            : invalid ? Palette.textDim
            : Palette.hairline
        content
            .font(Typography.app(DesignTokens.Text.Empty.size, DesignTokens.Text.Empty.weight))
            .foregroundStyle(isEnabled ? Palette.text : Palette.textFaint)
            .tint(Palette.brand)
            .padding(.horizontal, DesignTokens.Space.stackLarge)
            .frame(minHeight: DesignTokens.Size.searchField)
            .background(shape.fill(isEnabled ? Palette.surface : Palette.ground))
            .overlay(shape.strokeBorder(edge, lineWidth: DesignTokens.Size.hairline))
            .overlay {
                shape.inset(by: -DesignTokens.Size.hairline)
                    .strokeBorder(Palette.brand, lineWidth: DesignTokens.Size.hairline)
                    .opacity(ring ? 1 : 0)
            }
            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: ring)
            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: invalid)
    }
}

/// A field with its words (desktop `.form-field`): the label above, then the hint below, or in
/// its place the error line: a small `died` dot and the message in `text` ink (never red
/// words, never a red edge; give the field `.herdrField(invalid: true)`). VoiceOver reads the
/// field by the label with the error or hint as its hint, and hears a new error announced.
struct FormField<Field: View>: View {
    let label: String
    var hint: String?
    var error: String?
    @ViewBuilder var field: () -> Field
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ label: String, hint: String? = nil, error: String? = nil,
         @ViewBuilder field: @escaping () -> Field) {
        self.label = label
        self.hint = hint
        self.error = error
        self.field = field
    }

    var body: some View {
        let words = Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight)
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            Text(label)
                .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillName.weight))
                .foregroundStyle(isEnabled ? Palette.text : Palette.textFaint)
                .accessibilityHidden(true)
            field()
                .accessibilityLabel(Text(label))
                .accessibilityHint(Text(error ?? hint ?? ""))
            if let error {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    StatusDot(.died)
                    Text(error).foregroundStyle(Palette.text)
                }
                .font(words)
                .transition(AppMotion.opacityTransition)
                .accessibilityHidden(true)
            } else if let hint {
                Text(hint).font(words).foregroundStyle(Palette.textDim)
                    .transition(AppMotion.opacityTransition)
                    .accessibilityHidden(true)
            }
        }
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: error)
        .onChange(of: error) { _, newError in
            if let newError { AccessibilityNotification.Announcement(newError).post() }
        }
    }
}

extension Binding {
    /// A `Bool` binding that is true while the wrapped optional holds a value, and clears it
    /// when set to false: the `isPresented:` of an alert or dialog driven by optional state.
    func isPresent<Wrapped>() -> Binding<Bool> where Value == Wrapped? {
        Binding<Bool>(get: { wrappedValue != nil }, set: { if !$0 { wrappedValue = nil } })
    }
}
