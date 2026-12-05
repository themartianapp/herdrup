import SwiftUI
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
            // Match the frosted glass surface at the system-owned edges.
            .activityBackgroundTint(WidgetPalette.glassActivityTint)
            .activitySystemActionForegroundColor(WidgetPalette.text)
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

    private var visibleRows: [AgentActivityRow] {
        Array(state.rows.prefix(5))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LockScreenHeader(
                hostLabel: hostLabel,
                state: state,
                isLuminanceReduced: isLuminanceReduced
            )

            if visibleRows.isEmpty {
                emptyRowsFallback
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(visibleRows.enumerated()), id: \.offset) { index, row in
                        rowItem(row, isFirst: index == 0)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                if !isLuminanceReduced {
                    Rectangle().fill(.ultraThinMaterial)
                }
                Rectangle().fill(
                    WidgetPalette.glassBase.opacity(isLuminanceReduced ? 0.90 : 0.78)
                )
            }
        }
        .overlay {
            ContainerRelativeShape()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(isLuminanceReduced ? 0.14 : 0.28),
                            Color.white.opacity(isLuminanceReduced ? 0.06 : 0.10),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
        }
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

    /// Compact single-row fallback when `state.rows` is empty (older daemon APNs payloads
    /// predating `rows`, or initial `Connecting…` state). Never renders a blank banner.
    private var emptyRowsFallback: some View {
        Link(destination: state.deepLinkURL) {
            HStack(spacing: 10) {
                // Sized specifically for this 26pt slot at 1x/2x/3x (26/52/78 px) so
                // ActivityKit never rejects an over-resolution raster.
                Image("AppLogoSmall")
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        StatusMark(
                            status: state.status,
                            diameter: 9,
                            isUnconfirmed: state.markIsUnconfirmed
                        )
                        Text(state.presentationHeadline)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isLuminanceReduced ? WidgetPalette.textDim : WidgetPalette.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if let detail = fallbackDetail, !isLuminanceReduced {
                        Text(detail)
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(WidgetPalette.contextInk)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Spacer(minLength: 8)

                Text(state.status.label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isLuminanceReduced ? WidgetPalette.textDim : WidgetPalette.color(state.status))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .accessibilityIdentifier("live-activity-open")
    }

    private var fallbackDetail: String? {
        if let question = state.question, !question.isEmpty { return question }
        if state.needsYouCount > 0 { return AgentActivitySummary.line(state) }
        if state.totalCount > 0 { return "\(state.workingCount) working · \(state.totalCount) agents" }
        return nil
    }
}

/// Compact single-line header: leading bold `hostLabel` and centered fleet summary.
/// Uses `ViewThatFits` so short/medium host labels keep the summary dead-center while
/// very long hostnames truncate cleanly instead of colliding with the summary.
private struct LockScreenHeader: View {
    let hostLabel: String
    let state: AgentActivityAttributes.ContentState
    let isLuminanceReduced: Bool

    private var summaryText: String {
        AgentActivitySummary.bannerHeader(state)
    }

    private var summaryInk: Color {
        if isLuminanceReduced { return WidgetPalette.textDim }
        if state.needsYouCount > 0 { return WidgetPalette.waiting }
        if state.status == .stopped { return WidgetPalette.died }
        if state.workingCount > 0 { return WidgetPalette.text }
        return WidgetPalette.textDim
    }

    private var hostInk: Color {
        isLuminanceReduced ? WidgetPalette.textDim : WidgetPalette.text
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(hostLabel)
                    .font(WidgetFont.geistSemiBold(14))
                    .foregroundStyle(hostInk)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(summaryText)
                    .font(WidgetFont.geistSemiBold(13.5))
                    .foregroundStyle(summaryInk)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Color.clear
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: 1)
            }
            HStack(spacing: 8) {
                Text(hostLabel)
                    .font(WidgetFont.geistSemiBold(14))
                    .foregroundStyle(hostInk)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                Text(summaryText)
                    .font(WidgetFont.geistSemiBold(13.5))
                    .foregroundStyle(summaryInk)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
    }
}

/// One compact single-line agent row: 16pt leading glyph, baseline-aligned
/// `name · harness  context` run that truncates cleanly, and an untruncatable
/// right-aligned colored status word.
private struct LockScreenRow: View {
    let row: AgentActivityRow
    let isLuminanceReduced: Bool

    private var statusInk: Color {
        isLuminanceReduced ? WidgetPalette.textDim : WidgetPalette.color(row.status)
    }

    private var rowPrimaryText: Text {
        let base: Text = Text(row.name)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(isLuminanceReduced ? WidgetPalette.textDim : WidgetPalette.text)
        var combined = base
        if let harness = row.harness, !harness.isEmpty {
            let harnessRun: Text = Text(" · \(harness)")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isLuminanceReduced ? WidgetPalette.textFaint : WidgetPalette.harnessInk)
            combined = combined + harnessRun
        }
        if let context = row.context, !context.isEmpty, !isLuminanceReduced {
            let contextRun: Text = Text("  \(context)")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(WidgetPalette.contextInk)
            combined = combined + contextRun
        }
        return combined
    }

    var body: some View {
        HStack(spacing: 7) {
            RowLeadingIcon(row: row, isLuminanceReduced: isLuminanceReduced)
            rowPrimaryText
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 8)
            Text(row.status.label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(statusInk)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct RowLeadingIcon: View {
    let row: AgentActivityRow
    let isLuminanceReduced: Bool

    private var tint: Color {
        isLuminanceReduced ? WidgetPalette.textDim : WidgetPalette.color(row.status)
    }

    var body: some View {
        Group {
            switch row.status {
            case .needsYou:
                Image(systemName: row.unconfirmed ? "questionmark.circle" : "exclamationmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
            case .stopped:
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
            case .working:
                Image(systemName: Self.workingSymbol(for: row.harness))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(tint)
            case .idle:
                StatusMark(status: .idle, diameter: 10)
            }
        }
        .frame(width: 16, height: 16, alignment: .center)
        .accessibilityHidden(true)
    }

    private static func workingSymbol(for harness: String?) -> String {
        switch harness?.lowercased() {
        case "claude", "opus", "sonnet", "haiku":
            return "sparkles"
        case "codex", "openai":
            return "terminal"
        case "omp", "pi":
            return "bolt.fill"
        case "gemini":
            return "diamond.fill"
        default:
            return "circle.dotted"
        }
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
    /// Frosted dark translucent glass base tuned to keep >= 4.5:1 text legibility over
    /// both bright white and dark photo Lock Screen wallpapers.
    static let glassBase = Color(hex6: 0x101322)
    static let glassActivityTint = Color(hex6: 0x101322).opacity(0.68)
    static let text = Color(hex6: 0xEEF0F7)
    static let harnessInk = Color(hex6: 0xEEF0F7).opacity(0.82)
    static let contextInk = Color(hex6: 0xEEF0F7).opacity(0.58)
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
    /// Realistic 5-row fleets, mixed statuses, truncation stress, legacy empty-rows APNs
    /// fallback, connecting state, and Always-On dimmed presentation.
    private static let cases: [(String, AgentActivityState)] = [
        ("working · 5 rows", AgentActivityState(
            headline: "conductor456", status: .working, needsYouCount: 0,
            workingCount: 22, totalCount: 22,
            workingSince: Date().addingTimeInterval(-903).timeIntervalSince1970,
            agentID: "w1:p1",
            rows: [
                AgentActivityRow(id: "w1:p1", name: "conductor456", harness: "opus", context: "HQ conductor", status: .working),
                AgentActivityRow(id: "w1:p2", name: "door-2", harness: "sonnet", context: "hq-ext-plugin", status: .working),
                AgentActivityRow(id: "w1:p3", name: "eliran-onboarding-plugin", harness: nil, context: "eliran · box2box", status: .working),
                AgentActivityRow(id: "w1:p4", name: "orchestkit-site-design", harness: "codex", context: "orchestkit", status: .working),
                AgentActivityRow(id: "w1:p5", name: "guard-fps", harness: "sonnet", context: "hq-ext-plugin", status: .working),
            ])),
        ("needsYou · many", AgentActivityState(
            headline: "api-refactor", status: .needsYou, needsYouCount: 3,
            workingCount: 7, totalCount: 18, workingSince: nil,
            blockedSince: Date().addingTimeInterval(-252).timeIntervalSince1970,
            question: "Run migration on prod db?", agentID: "a1",
            rows: [
                AgentActivityRow(id: "a1", name: "api-refactor", harness: "claude", context: "herdrup-api", status: .needsYou),
                AgentActivityRow(id: "a2", name: "prod-deploy", harness: "codex", context: "infra-prod", status: .needsYou),
                AgentActivityRow(id: "a3", name: "ios-release", harness: "omp", context: "herdrup", status: .needsYou),
                AgentActivityRow(id: "a4", name: "index-rebuild", harness: "claude", context: "search-svc", status: .working),
                AgentActivityRow(id: "a5", name: "docs-sweep", harness: "gemini", context: "docs", status: .working),
            ])),
        ("mixed · all statuses", AgentActivityState(
            headline: "schema-migrator", status: .needsYou, needsYouCount: 2,
            unconfirmedCount: 1, workingCount: 1, totalCount: 5, workingSince: nil,
            blockedSince: Date().addingTimeInterval(-120).timeIntervalSince1970,
            agentID: "m1",
            rows: [
                AgentActivityRow(id: "m1", name: "schema-migrator", harness: "claude", context: "billing-db", status: .needsYou),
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

    /// Both wallpapers exercise the frosted dark glass banner to verify legibility over
    /// bright and dark backgrounds alike.
    private static let backdrops: [(String, LinearGradient)] = [
        ("bright", LinearGradient(colors: [Color(white: 1.0), Color(white: 0.82)],
                                  startPoint: .top, endPoint: .bottom)),
        ("dark", LinearGradient(colors: [Color(white: 0.16), Color(white: 0.04)],
                                startPoint: .top, endPoint: .bottom)),
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                ForEach(Array(Self.backdrops.enumerated()), id: \.offset) { _, backdrop in
                    ForEach(Array(Self.cases.enumerated()), id: \.offset) { _, item in
                        card(item, backdrop: backdrop)
                    }
                    card(("working · always-on", Self.cases[0].1), backdrop: backdrop, dimmed: true)
                    card(("needsYou · always-on", Self.cases[1].1), backdrop: backdrop, dimmed: true)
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
        backdrop: (String, LinearGradient),
        dimmed: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(item.0) · \(backdrop.0)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            LockScreenView(hostLabel: "tower", state: item.1)
                .environment(\.isLuminanceReduced, dimmed)
                .frame(width: 353)
                .containerShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(10)
                .background(backdrop.1)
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
