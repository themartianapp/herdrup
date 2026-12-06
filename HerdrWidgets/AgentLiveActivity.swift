import SwiftUI
import UIKit
import WidgetKit
import ActivityKit

struct AgentLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AgentActivityAttributes.self) { context in
            LockScreenView(
                hostLabel: context.attributes.hostLabel,
                state: context.state
            )
            .widgetURL(context.state.deepLinkURL)
            // A clear tint and no surface of our own, so only the system's frosted platter shows
            // (owner chose the system glass, 2026-12-06). Without a tint iOS 26 fills the card
            // solid black (the simulator's real Lock Screen shot at cd62d0f0); a widget's own
            // material cannot sample the wallpaper, so the glass has to be the system's. The
            // card's ink follows the system appearance through `LockInk`. A tint plus an opaque
            // fill here is what made build 1.3.36 a solid dark slab on the device.
            .activityBackgroundTint(Color.clear)
        } dynamicIsland: { context in
            DynamicIsland {
                // THE SPEC'S REGION MAP LOST ON DEVICE. It puts the hero leading, the
                // agent and its question in `.center` and a three-line fleet column
                // trailing; on a real island the corners are narrower than the design
                // assumed, so the centre was squeezed to a few characters and the
                // trailing column collapsed to a stack of ellipses — the owner's
                // screenshot of build 145 shows exactly that, a mark, a name and "…".
                //
                // So the sides carry ONE short thing each and the real content gets the
                // full-width bottom region, which is the arrangement the owner judged
                // better on their phone. Type sizes, weights and tokens stay the
                // spec's; only which region holds what has moved.
                DynamicIslandExpandedRegion(.leading) {
                    ExpandedHero(state: context.state)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    ExpandedHost(hostLabel: context.attributes.hostLabel)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ExpandedBody(
                        hostLabel: context.attributes.hostLabel,
                        state: context.state
                    )
                }
            } compactLeading: {
                StatusMark(
                    status: context.state.status,
                    diameter: 10,
                    isUnconfirmed: context.state.markIsUnconfirmed
                )
            } compactTrailing: {
                CompactCount(state: context.state)
            } minimal: {
                StatusMark(
                    status: context.state.status,
                    diameter: 14,
                    isUnconfirmed: context.state.markIsUnconfirmed
                )
                .frame(width: 36, height: 36)
            }
            .widgetURL(context.state.deepLinkURL)
            .keylineTint(context.state.markColor)
        }
    }
}

private struct CompactCount: View {
    let state: AgentActivityAttributes.ContentState

    @ViewBuilder
    var body: some View {
        if state.needsYouCount > 0 {
            Text(state.needsYouCount.compactCount)
                .font(WidgetFont.plexSemiBold(13))
                .monospacedDigit()
                .foregroundStyle(WidgetPalette.waiting)
        } else if state.workingCount > 0 {
            Text(state.workingCount.compactCount)
                .font(WidgetFont.plexMedium(13))
                .monospacedDigit()
                .foregroundStyle(WidgetPalette.working)
        }
    }
}

/// LEADING · the hero. Spec: mark 10 pt + count in Plex Mono SemiBold 26 pt
/// monospacedDigit `waiting`, caption "need you" in Geist 12 pt `textDim`.
///
/// At ONE the number is dropped and the mark sits alone beside the name — one agent
/// does not need counting — and at zero the caption goes too, because a hero that
/// says "need you" over nothing is a lie the zero state exists to avoid.
private struct ExpandedHero: View {
    let state: AgentActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 7) {
                StatusMark(
                    status: state.status,
                    diameter: 10,
                    isUnconfirmed: state.markIsUnconfirmed
                )
                if state.needsYouCount > 1 {
                    // `compactCount` so 100 waiting reads "99+" here and in the compact
                    // pill alike; it also bounds the corner at three glyphs.
                    Text(state.needsYouCount.compactCount)
                        .font(WidgetFont.plexSemiBold(26))
                        .monospacedDigit()
                        .foregroundStyle(WidgetPalette.waiting)
                }
            }
            if state.needsYouCount > 0 {
                Text(state.markIsUnconfirmed ? "may need you" : "need you")
                    .font(WidgetFont.geist(12))
                    .foregroundStyle(WidgetPalette.textDim)
            }
        }
        .lineLimit(1)
    }
}

/// TRAILING · WHICH MACHINE, one line. The spec's three-line fleet column does not fit
/// the real corner: on device it rendered as three ellipses. The counts move into the
/// bottom row, which has the width for them.
private struct ExpandedHost: View {
    let hostLabel: String

    var body: some View {
        Text(hostLabel)
            .font(WidgetFont.plex(11))
            .foregroundStyle(WidgetPalette.islandTextFaint)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

/// BOTTOM · what the card is about, across the island's full width: the agent, what it
/// is asking, how long it has been waiting, how much of the fleet is busy, and the one
/// action. Type stays the spec's — headline Geist SemiBold 16 pt `text`, question Plex
/// Mono 12 pt `textDim`, the faint line Plex Mono 11 pt — only the region changed.
private struct ExpandedBody: View {
    let hostLabel: String
    let state: AgentActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            content
            if state.needsYouCount > 0 || state.status == .stopped {
                ActivityAction(
                    title: state.headline.isEmpty ? "Open herdrup" : "Open \(state.headline)",
                    destination: state.deepLinkURL
                )
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(headline)
                .font(WidgetFont.geistSemiBold(16))
                .foregroundStyle(WidgetPalette.text)
                .lineLimit(1)
            if let question = state.question, !question.isEmpty {
                Text(question)
                    .font(WidgetFont.plex(12))
                    .foregroundStyle(WidgetPalette.textDim)
                    .lineLimit(1)
            }
            age
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var headline: String {
        state.presentationHeadline
    }

    /// The faint line: the timer that matters in this state, then the fleet counts. The
    /// counts live here rather than in a trailing column because the real corner cannot
    /// hold three lines — on device it rendered them as three ellipses.
    @ViewBuilder
    private var age: some View {
        HStack(spacing: 4) {
            if state.needsYouCount > 0, let since = state.blockedSince {
                Text("waiting")
                Text(Date(timeIntervalSince1970: since), style: .timer)
                    .monospacedDigit()
                Text("·")
            } else if state.status == .working, state.workingCount == 1,
                      let since = state.workingSince {
                Text(Date(timeIntervalSince1970: since), style: .timer)
                    .monospacedDigit()
                Text("·")
            }
            Text("\(state.workingCount) working · \(state.totalCount) agents")
        }
        .font(WidgetFont.plex(11))
        .foregroundStyle(WidgetPalette.islandTextFaint)
        .lineLimit(1)
        .truncationMode(.tail)
    }
}

private struct LockScreenView: View {
    let hostLabel: String
    let state: AgentActivityAttributes.ContentState
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    /// Four rows, the approved design A (owner, 2026-12-05): the header's two counts cover the
    /// rest of the fleet, and five 24 pt rows would not fit under the 160 pt ceiling.
    private var visibleRows: [AgentActivityRow] {
        Array(state.rows.prefix(4))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LockScreenHeader(
                hostLabel: hostLabel,
                state: state,
                isLuminanceReduced: isLuminanceReduced
            )

            if visibleRows.isEmpty {
                emptyRowsFallback
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(visibleRows.enumerated()), id: \.offset) { index, row in
                        rowItem(row, isFirst: index == 0)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func rowItem(_ row: AgentActivityRow, isFirst: Bool) -> some View {
        if !row.id.isEmpty {
            if isFirst {
                Link(destination: AgentActivityDeepLink.url(agentID: row.id)) {
                    LockScreenRow(row: row, isLuminanceReduced: isLuminanceReduced)
                }
                .accessibilityIdentifier("live-activity-open")
            } else {
                Link(destination: AgentActivityDeepLink.url(agentID: row.id)) {
                    LockScreenRow(row: row, isLuminanceReduced: isLuminanceReduced)
                }
            }
        } else if isFirst {
            LockScreenRow(row: row, isLuminanceReduced: isLuminanceReduced)
                .accessibilityIdentifier("live-activity-open")
        } else {
            LockScreenRow(row: row, isLuminanceReduced: isLuminanceReduced)
        }
    }

    /// Single-row fallback when `state.rows` is empty (a herdr server push, which carries no
    /// rows, or the initial `Connecting…` state), drawn like one roster row so the card keeps
    /// its shape. The header above it already carries the logo and the counts.
    private var emptyRowsFallback: some View {
        Link(destination: state.deepLinkURL) {
            HStack(spacing: 8) {
                LockScreenDot(
                    status: state.status,
                    isUnconfirmed: state.markIsUnconfirmed,
                    isLuminanceReduced: isLuminanceReduced
                )
                fallbackText
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 24)
        }
        .accessibilityIdentifier("live-activity-open")
    }

    private var fallbackText: Text {
        var text = Text(state.presentationHeadline)
            .font(WidgetFont.geistSemiBold(15))
            .foregroundStyle(isLuminanceReduced ? LockInk.textDim : LockInk.text)
        if let question = state.question, !question.isEmpty, !isLuminanceReduced {
            text = text + Text("  \(question)")
                .font(WidgetFont.geist(13))
                .foregroundStyle(LockInk.context)
        }
        return text
    }
}

/// Logo and host on the left; the waiting and working counts on the right as plain text, each
/// after its dot. No pills or tinted capsules: the owner removed them from design A.
private struct LockScreenHeader: View {
    let hostLabel: String
    let state: AgentActivityAttributes.ContentState
    let isLuminanceReduced: Bool

    private var countInk: Color {
        isLuminanceReduced ? LockInk.textDim : LockInk.harness
    }

    var body: some View {
        HStack(spacing: 8) {
            // Its own 20/40/60 px asset: ActivityKit rejects a raster larger than its slot.
            Image("AppLogoHeader")
                .resizable()
                .interpolation(.high)
                .frame(width: 20, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .accessibilityHidden(true)
            Text(hostLabel)
                .font(WidgetFont.geistSemiBold(15))
                .foregroundStyle(isLuminanceReduced ? LockInk.textDim : LockInk.text)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            counts
                .font(WidgetFont.geist(13))
                .foregroundStyle(countInk)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
        }
        .frame(height: 22)
    }

    /// "N need you" uses the shared wording rule (so an unconfirmed wait reads "may need you",
    /// as on every other surface). With nothing waiting or working there is no count to show,
    /// so the banner wording ("All clear · N agents", "Stopped", "Connecting…") stands alone,
    /// unless the fallback row below already says the same words.
    @ViewBuilder
    private var counts: some View {
        HStack(spacing: 12) {
            if state.needsYouCount > 0 {
                count(AgentActivitySummary.line(state), status: .needsYou, unconfirmed: state.markIsUnconfirmed)
            }
            if state.workingCount > 0 {
                count("\(state.workingCount) working", status: .working, unconfirmed: false)
            }
            if state.needsYouCount == 0, state.workingCount == 0,
               !(state.rows.isEmpty && AgentActivitySummary.bannerHeader(state) == state.presentationHeadline) {
                Text(AgentActivitySummary.bannerHeader(state))
            }
        }
    }

    private func count(_ text: String, status: AgentActivityAttributes.Status, unconfirmed: Bool) -> some View {
        HStack(spacing: 6) {
            LockScreenDot(status: status, isUnconfirmed: unconfirmed, isLuminanceReduced: isLuminanceReduced)
            Text(text)
        }
    }
}

/// One agent: its status dot, the name, `harness · context` in faint ink, and on the right
/// how long a waiting or working agent has been in that state.
private struct LockScreenRow: View {
    let row: AgentActivityRow
    let isLuminanceReduced: Bool

    private var detail: String? {
        let parts = [row.harness, row.context].compactMap { part -> String? in
            guard let part, !part.isEmpty else { return nil }
            return part
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Always-On drops the detail and the timer, so the status takes the detail's place as a
    /// plain word: the dimmed dots alone cannot tell a waiting row from a stopped one.
    private var statusWord: String {
        row.status == .needsYou && row.unconfirmed ? "may need you" : row.status.label.lowercased()
    }

    /// The name, then `harness · context` in normal mode. In Always-On the status word is a
    /// separate label after it (see `body`), so a long name truncates before the status does.
    private var label: Text {
        var text = Text(row.name)
            .font(WidgetFont.geistSemiBold(15))
            .foregroundStyle(isLuminanceReduced ? LockInk.textDim : LockInk.text)
        if !isLuminanceReduced, let detail {
            text = text + Text("  \(detail)")
                .font(WidgetFont.geist(13))
                .foregroundStyle(LockInk.context)
        }
        return text
    }

    private enum Elapsed {
        case ticking(Date)
        case days(Int)
    }

    /// A Live Activity is a snapshot between pushes, so a static "3m" would freeze; the
    /// system `.timer` style is the one text that keeps counting on a locked phone. Idle and
    /// stopped rows show no time, and Always-On drops it with the other secondary text.
    private var elapsed: Elapsed? {
        guard !isLuminanceReduced, row.status == .needsYou || row.status == .working,
              let since = row.since, since > 0 else { return nil }
        let now = Date()
        // `since` is the host's clock; if it runs ahead of the phone's, a future start
        // would make the system timer count down to zero first.
        let start = min(Date(timeIntervalSince1970: since), now)
        let seconds = now.timeIntervalSince(start)
        // From one day on, a day count, which keeps the column under "100:00:00", the first
        // timer value wider than 58 pt. It cannot tick, so it reads as a lower bound ("2d+")
        // that stays true however long the card goes without a push.
        if seconds >= 86_400 { return .days(Int(min(seconds / 86_400, 999))) }
        return .ticking(start)
    }

    private func elapsedText(_ elapsed: Elapsed) -> Text {
        switch elapsed {
        case .ticking(let start): return Text(start, style: .timer)
        case .days(let days): return Text("\(days)d+")
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            LockScreenDot(
                status: row.status,
                isUnconfirmed: row.status == .needsYou && row.unconfirmed,
                isLuminanceReduced: isLuminanceReduced
            )
            label
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if isLuminanceReduced {
                // Its own label at its full width: the name truncates first.
                Text(statusWord)
                    .font(WidgetFont.geist(13))
                    .foregroundStyle(LockInk.context)
                    .lineLimit(1)
                    .fixedSize()
            }
            if let elapsed {
                // A `.timer` Text claims the widest value it could show; pin its width. Small
                // digits on the system glass need more than the context ink to read over a
                // bright wallpaper.
                elapsedText(elapsed)
                    .font(WidgetFont.plex(12))
                    .monospacedDigit()
                    .foregroundStyle(LockInk.harness)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 58, alignment: .trailing)
            }
        }
        .frame(height: 24)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.name), \(row.status.label)")
    }
}

/// The lock-screen card's one mark per item: a plain 8 pt dot in the status colour, hollow
/// only for a waiting state the host could not confirm. Status is never a coloured word or
/// card here; the dot is the only colour in the row. Always-On keeps the hue, dimmed.
private struct LockScreenDot: View {
    let status: AgentActivityAttributes.Status
    var isUnconfirmed = false
    let isLuminanceReduced: Bool

    private var tint: Color {
        LockInk.color(status).opacity(isLuminanceReduced ? 0.7 : 1)
    }

    var body: some View {
        Group {
            if isUnconfirmed {
                Circle().strokeBorder(tint, lineWidth: 1.5)
            } else {
                Circle().fill(tint)
            }
        }
        .frame(width: 8, height: 8)
        .accessibilityHidden(true)
    }
}

/// The spec's `Open` control: a hairline-weight outline, 44 pt, deep-linking to the
/// agent it names. Its sibling `Approve` — ink fill on a `ground` label, an `AppIntent` that
/// answers without opening the app — is deliberately absent: nothing writes
/// `AgentActivityState.defaultAnswer`, and the spec hides Approve exactly then.
private struct ActivityAction: View {
    let title: String
    let destination: URL

    var body: some View {
        Link(destination: destination) {
            Text(title)
                .font(WidgetFont.geistSemiBold(15))
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(WidgetPalette.text)
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        // `textFaint` measures 3.5:1 against the gradient's foot, the
                        // dimmest token that still reads as an edge there. The old
                        // `hairline` measured 1.5:1 and is gone from this file.
                        .strokeBorder(WidgetPalette.textFaint, lineWidth: 1)
                }
        }
        .accessibilityIdentifier("live-activity-open")
    }
}


private struct StatusMark: View {
    let status: AgentActivityAttributes.Status
    var diameter: CGFloat = 10
    var isUnconfirmed = false

    private var tint: Color { WidgetPalette.color(status) }

    /// No disc behind the mark any more: every surface this renders on — the island's
    /// black, the lock card's gradient, the Always-On panel — is one this file paints,
    /// and the hue measures 4.9:1 or better against all three. The disc existed only
    /// while the card sat on the system's surface over an unknown wallpaper.
    @ViewBuilder
    var body: some View {
        switch status {
        case .needsYou:
            if isUnconfirmed {
                Circle()
                    .strokeBorder(tint, lineWidth: max(1.5, diameter * 0.16))
                    .frame(width: diameter, height: diameter)
            } else {
                Circle()
                    .fill(tint)
                    .frame(width: diameter, height: diameter)
            }
        case .working:
            Circle()
                .strokeBorder(tint, lineWidth: max(1.5, diameter * 0.16))
                .frame(width: diameter, height: diameter)
        case .idle:
            Circle()
                .fill(tint)
                .frame(width: max(4, diameter * 0.42), height: max(4, diameter * 0.42))
                .frame(width: diameter, height: diameter)
        case .stopped:
            ZStack {
                Circle()
                    .strokeBorder(tint, lineWidth: max(1.5, diameter * 0.15))
                Capsule()
                    .fill(tint)
                    .frame(width: diameter * 0.62, height: max(1.5, diameter * 0.14))
            }
            .frame(width: diameter, height: diameter)
        }
    }
}

private enum WidgetFont {
    static func geist(_ size: CGFloat) -> Font { .custom("Geist-Regular", fixedSize: size) }
    static func geistSemiBold(_ size: CGFloat) -> Font { .custom("Geist-SemiBold", fixedSize: size) }
    static func plex(_ size: CGFloat) -> Font { .custom("IBMPlexMono", fixedSize: size) }
    static func plexMedium(_ size: CGFloat) -> Font { .custom("IBMPlexMono-Medm", fixedSize: size) }
    static func plexSemiBold(_ size: CGFloat) -> Font { .custom("IBMPlexMono-SmBld", fixedSize: size) }
}

private enum WidgetPalette {
    static let ground = Color(hex6: 0x13162A)
    static let text = Color(hex6: 0xEEF0F7)
    /// Lift the small island text above the lock-screen token for contrast on black.
    static let islandTextFaint = Color(hex6: 0x767DA3)
    static let textDim = Color(hex6: 0x99A0BC)
    static let textFaint = Color(hex6: 0x666D91)
    static let waiting = Color(hex6: 0xF0B24A)
    static let died = Color(hex6: 0xF06A60)
    static let working = Color(hex6: 0x7AB8FF)

    static func color(_ status: AgentActivityAttributes.Status) -> Color {
        switch status {
        case .needsYou: return waiting
        case .working: return working
        case .idle: return textDim
        case .stopped: return died
        }
    }
}

/// The Lock Screen card's ink. The card sits on the system's own glass, light in Light Mode
/// and dark in Dark Mode, so every colour has both: the light values are dark ink, and status
/// hues deep enough to read as dots on a pale surface. The island stays on `WidgetPalette`:
/// it is always black.
private enum LockInk {
    static let text = adaptive(light: 0x1B1D24, dark: 0xEEF0F7)
    static let harness = adaptive(light: 0x1B1D24, dark: 0xEEF0F7, opacity: 0.80)
    static let context = adaptive(light: 0x1B1D24, dark: 0xEEF0F7, opacity: 0.58)
    static let textDim = adaptive(light: 0x4D5366, dark: 0x99A0BC)
    static let waiting = adaptive(light: 0xC98A12, dark: 0xF0B24A)
    static let died = adaptive(light: 0xD8483D, dark: 0xF06A60)
    static let working = adaptive(light: 0x2F7FE0, dark: 0x7AB8FF)

    static func color(_ status: AgentActivityAttributes.Status) -> Color {
        switch status {
        case .needsYou: return waiting
        case .working: return working
        case .idle: return textDim
        case .stopped: return died
        }
    }

    private static func adaptive(light: UInt32, dark: UInt32, opacity: CGFloat = 1) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: opacity
            )
        })
    }
}

private extension AgentActivityState {
    // `markIsUnconfirmed` lives in `Shared/AgentActivityState.swift`, not here: it decides
    // whether the mark renders hollow, and a rule in this target cannot be executed by any
    // test.

    var markColor: Color { WidgetPalette.color(status) }


    var deepLinkURL: URL { AgentActivityDeepLink.url(agentID: agentID) }
}

private extension Int {
    var compactCount: String { self >= 100 ? "99+" : String(self) }
}

private extension Color {
    init(hex6: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex6 >> 16) & 0xFF) / 255,
            green: Double((hex6 >> 8) & 0xFF) / 255,
            blue: Double(hex6 & 0xFF) / 255,
            opacity: 1
        )
    }
}

#if DEBUG
/// EVERY PREVIOUS ROUND OF THIS LAYOUT WAS JUDGED BY ARITHMETIC. XCUITest cannot see a
/// Live Activity, so the lock-screen card and the expanded island shipped unlooked-at
/// three times, and twice came back wrong from the owner's phone.
///
/// This gallery renders the SAME view types the widget renders — same file, same
/// private types — over the two backdrops that decide legibility, plus the ALWAYS-ON
/// card, which `.environment(\.isLuminanceReduced, true)` reaches without a real
/// dimmed screen.
///
/// WHAT IT DOES NOT PROVE: the system's own composition. The island's expanded regions
/// are laid out here by hand inside a black container at roughly the island's width —
/// so the types, colours and spacing inside each region are real, and the geometry
/// around them is an approximation, because `DynamicIslandExpandedRegion` cannot be
/// hosted outside ActivityKit. The banner's container and corner radius are likewise
/// the system's, not this view's.
///
/// Reached only through `ScreenshotMock.widgets`; the shipping app has no path to it.
struct WidgetGallery: View {
    /// Design A's two approved states first (one waiting, all working), then mixed statuses,
    /// truncation stress, the rows-less server push fallback, connecting, and Always-On.
    private static let cases: [(String, AgentActivityState)] = [
        ("one waiting", AgentActivityState(
            headline: "herdr-app", status: .needsYou, needsYouCount: 1,
            workingCount: 14, totalCount: 22, workingSince: nil,
            blockedSince: ago(192),
            question: "Merge PR #1102 into main?", agentID: "a1",
            rows: [
                AgentActivityRow(id: "a1", name: "herdr-app", harness: "omp", context: "herdr", status: .needsYou, since: ago(192)),
                AgentActivityRow(id: "a2", name: "jarvis", harness: "claude", context: "fleet-tools", status: .working, since: ago(2_465)),
                AgentActivityRow(id: "a3", name: "agy", harness: "gemini", context: "herdrup", status: .working, since: ago(731)),
                AgentActivityRow(id: "a4", name: "fleetup", harness: "omp", context: "fleetup", status: .working, since: ago(7_514)),
                AgentActivityRow(id: "a5", name: "lenscale", harness: "codex", context: "lenscale", status: .idle, since: ago(900)),
            ])),
        ("all working", AgentActivityState(
            headline: "jarvis", status: .working, needsYouCount: 0,
            workingCount: 15, totalCount: 22,
            workingSince: ago(2_465),
            agentID: "w1",
            rows: [
                AgentActivityRow(id: "w1", name: "jarvis", harness: "claude", context: "fleet-tools", status: .working, since: ago(2_465)),
                AgentActivityRow(id: "w2", name: "agy", harness: "gemini", context: "herdrup", status: .working, since: ago(731)),
                AgentActivityRow(id: "w3", name: "fleetup", harness: "omp", context: "fleetup", status: .working, since: ago(7_514)),
                AgentActivityRow(id: "w4", name: "herdr-app", harness: "omp", context: "herdr", status: .working, since: ago(372)),
                AgentActivityRow(id: "w5", name: "lenscale", harness: "codex", context: "lenscale", status: .working, since: ago(1_080)),
            ])),
        ("mixed · all statuses", AgentActivityState(
            headline: "schema-migrator", status: .needsYou, needsYouCount: 2,
            unconfirmedCount: 1, workingCount: 1, totalCount: 5, workingSince: nil,
            blockedSince: Date().addingTimeInterval(-120).timeIntervalSince1970,
            agentID: "m1",
            rows: [
                AgentActivityRow(id: "m1", name: "schema-migrator", harness: "claude", context: "billing-db", status: .needsYou, since: ago(266_400)),
                AgentActivityRow(id: "m2", name: "flaky-e2e", harness: "codex", context: "ci-runner", status: .stopped),
                AgentActivityRow(id: "m3", name: "mac-studio/build", harness: "omp", context: "xcode-ci", status: .needsYou, unconfirmed: true),
                AgentActivityRow(id: "m4", name: "worker-pool", harness: "claude", context: "queue-svc", status: .working),
                AgentActivityRow(id: "m5", name: "triage-bot", harness: "gemini", context: "support", status: .idle),
            ])),
        ("long names · truncation", AgentActivityState(
            headline: "extremely-long-agent-name-for-lock-screen-testing", status: .working,
            needsYouCount: 0, workingCount: 5, totalCount: 5, workingSince: nil, agentID: "l1",
            rows: [
                AgentActivityRow(id: "l1", name: "extremely-long-agent-name-for-lock…", harness: "claude-opus-4", context: "monorepo-service-alpha", status: .needsYou),
                AgentActivityRow(id: "l2", name: "federated-peer/very-long-worker-name", harness: "codex", context: "eu-west · checkout-api", status: .working),
                AgentActivityRow(id: "l3", name: "database-compaction-coordinator-v2", harness: "omp", context: "postgres-cluster", status: .stopped),
                AgentActivityRow(id: "l4", name: "frontend-design-system-audit-agent", harness: "sonnet", context: "design-tokens", status: .working),
                AgentActivityRow(id: "l5", name: "nightly-regression-watch-sentinel", harness: "gemini", context: "qa-suite", status: .idle),
            ])),
        ("needsYou · unconfirmed", AgentActivityState(
            headline: "remote-build", status: .needsYou, needsYouCount: 3,
            unconfirmedCount: 3, workingCount: 0, totalCount: 3, workingSince: nil,
            agentID: "a7",
            rows: [
                AgentActivityRow(id: "a7", name: "mac-mini/remote-build", harness: "claude", context: "herdrup", status: .needsYou, unconfirmed: true),
                AgentActivityRow(id: "a8", name: "mac-mini/ios-archive", harness: "codex", context: "herdrup", status: .needsYou, unconfirmed: true),
                AgentActivityRow(id: "a9", name: "mac-mini/testflight", harness: "omp", context: "release", status: .needsYou, unconfirmed: true),
            ])),
        ("empty rows · legacy APNs", AgentActivityState(
            headline: "api-refactor", status: .needsYou, needsYouCount: 2,
            workingCount: 3, totalCount: 9, workingSince: nil,
            blockedSince: Date().addingTimeInterval(-95).timeIntervalSince1970,
            question: "Run migration on prod db?", agentID: "legacy-1")),
        ("connecting · empty", AgentActivityState(
            headline: "Connecting…", status: .idle, needsYouCount: 0,
            workingCount: 0, totalCount: 0, workingSince: nil)),
        ("stopped", AgentActivityState(
            headline: "flaky-e2e", status: .stopped, needsYouCount: 0,
            workingCount: 0, totalCount: 2, workingSince: nil, agentID: "s1",
            rows: [
                AgentActivityRow(id: "s1", name: "flaky-e2e", harness: "codex", context: "herdrup", status: .stopped),
                AgentActivityRow(id: "s2", name: "sim-harness", harness: "claude", context: "herdrup", status: .stopped),
            ])),
        ("idle · all clear", AgentActivityState(
            headline: "docs-sweep", status: .idle, needsYouCount: 0,
            workingCount: 0, totalCount: 12, workingSince: nil, agentID: "i1",
            rows: [
                AgentActivityRow(id: "i1", name: "docs-sweep", harness: "claude", context: "herdrup", status: .idle),
                AgentActivityRow(id: "i2", name: "release-notes", harness: "omp", context: "changelog", status: .idle),
            ])),
    ]

    /// Light Mode over a bright wallpaper and Dark Mode over a dark one, each card on a material
    /// standing in for the system glass. The stand-in is an approximation: the real surface is
    /// the system's, so the gallery test also captures a real Live Activity (see the test).
    private static let backdrops: [(String, ColorScheme, LinearGradient)] = [
        ("light mode", .light, LinearGradient(colors: [Color(white: 1.0), Color(white: 0.82)],
                                              startPoint: .top, endPoint: .bottom)),
        ("dark mode", .dark, LinearGradient(colors: [Color(white: 0.16), Color(white: 0.04)],
                                            startPoint: .top, endPoint: .bottom)),
    ]

    /// The state the app starts as a real Live Activity for the gallery test's Lock Screen shot.
    static var lockScreenSample: AgentActivityState? {
        cases.first(where: { $0.0 == "mixed · all statuses" })?.1
    }

    /// Unix seconds `seconds` ago, so the row timers read as live values in the gallery.
    private static func ago(_ seconds: TimeInterval) -> Double {
        Date().addingTimeInterval(-seconds).timeIntervalSince1970
    }

    /// The cases also drawn in Always-On, by title: long names included, where the status
    /// word must survive a truncated name.
    private static let alwaysOnTitles = ["one waiting", "all working", "mixed · all statuses", "long names · truncation"]

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                ForEach(Array(Self.backdrops.enumerated()), id: \.offset) { _, backdrop in
                    ForEach(Array(Self.cases.enumerated()), id: \.offset) { _, item in
                        card(item, backdrop: backdrop)
                    }
                    ForEach(Self.alwaysOnTitles, id: \.self) { title in
                        if let state = Self.cases.first(where: { $0.0 == title })?.1 {
                            card(("\(title) · always-on", state), backdrop: backdrop, dimmed: true)
                        }
                    }
                }
                ForEach(Array(Self.cases.enumerated()), id: \.offset) { _, item in
                    island(item)
                }
                ForEach(Array(Self.cases.enumerated()), id: \.offset) { _, item in
                    pills(item)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .background(Color.black)
        .accessibilityIdentifier("widget-gallery")
    }

    /// Render the production card at the design's phone width over a wallpaper swatch.
    private func card(
        _ item: (String, AgentActivityState),
        backdrop: (String, ColorScheme, LinearGradient),
        dimmed: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(item.0) · \(backdrop.0)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            LockScreenView(hostLabel: "tower", state: item.1)
                .environment(\.isLuminanceReduced, dimmed)
                .frame(width: 353)
                .background(.regularMaterial)
                .containerShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .environment(\.colorScheme, backdrop.1)
                .padding(10)
                .background(backdrop.2)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
    }

    /// The expanded island's regions, laid out by hand because ActivityKit owns the
    /// real container. The corners are framed NARROW on purpose — 84 pt, tighter than
    /// the device — so a layout that only survives a generous mock fails here first.
    /// That is the failure build 145 shipped: a trailing column that became ellipses.
    private func island(_ item: (String, AgentActivityState)) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("island · \(item.0)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    ExpandedHero(state: item.1)
                        .padding(.leading, 4)
                        .frame(width: 84, alignment: .leading)
                    Spacer(minLength: 0)
                    ExpandedHost(hostLabel: "hetzner-ts")
                        .padding(.trailing, 4)
                        .frame(width: 84, alignment: .trailing)
                }
                ExpandedBody(hostLabel: "hetzner-ts", state: item.1)
            }
            .padding(12)
            .frame(width: 353)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 36, style: .continuous))
        }
    }

    /// The COMPACT pill and the MINIMAL circle, the two presentations that survive when
    /// the island is not expanded.
    private func pills(_ item: (String, AgentActivityState)) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("compact + minimal · \(item.0)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            HStack(spacing: 16) {
                HStack(spacing: 8) {
                    StatusMark(
                        status: item.1.status,
                        diameter: 10,
                        isUnconfirmed: item.1.markIsUnconfirmed
                    )
                    CompactCount(state: item.1)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.black))

                StatusMark(
                    status: item.1.status,
                    diameter: 14,
                    isUnconfirmed: item.1.markIsUnconfirmed
                )
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Color.black))
            }
        }
    }
}
#endif
