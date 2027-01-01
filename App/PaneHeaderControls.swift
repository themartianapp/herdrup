import HerdrKit
import SwiftUI
import UIKit

// The agent page's header controls (#358), shared by the owner's terminal pane
// (`TerminalPaneContent`) and a guest's shared-agent page (`GuestPaneView`): the round back
// button, the top-right capsule and its buttons, the ⋯ menu's label and the sections both
// pages offer, and the "Latest" pill over the terminal.

private struct DetailLeadingSidebarClearanceKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// Leading clearance reserved for the floating "Show sidebar" button when the iPad
    /// sidebar is collapsed, so `PaneHeaderBackButton` sits beside it without overlapping.
    var detailLeadingSidebarClearance: CGFloat {
        get { self[DetailLeadingSidebarClearanceKey.self] }
        set { self[DetailLeadingSidebarClearanceKey.self] = newValue }
    }
}

/// The back button at the header's leading edge: a 44 × 44 smoked-glass circle matching
/// `PaneHeaderCapsule` and `SectionTopBar`.
struct PaneHeaderBackButton: View {
    var identifier: String?
    let action: () -> Void
    @Environment(\.detailLeadingSidebarClearance) private var sidebarClearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder var body: some View {
        let button = Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Palette.text)
                .frame(width: DesignTokens.Size.topBarRow, height: DesignTokens.Size.topBarRow)
                .gramGlass(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PaneHeaderCirclePressStyle())
        .hoverEffect(.highlight)
        .accessibilityLabel("Back")
        .help("Back")
        .padding(.leading, sidebarClearance)
        .animation(AppMotion.sidebar(reduceMotion: reduceMotion), value: sidebarClearance)
        if let identifier { button.accessibilityIdentifier(identifier) } else { button }
    }
}

struct PaneHeaderCirclePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(PaneHeaderCirclePressLook(pressed: configuration.isPressed))
    }
}

private struct PaneHeaderCirclePressLook: ViewModifier {
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed && !reduceMotion && AppMotion.allowed ? 0.93 : 1)
            .opacity(pressed ? 0.85 : 1)
            .animation(AppMotion.press(reduceMotion: reduceMotion), value: pressed)
    }
}

/// The header's top-right capsule: its buttons side by side (40 × 44 each) on one
/// smoked-glass capsule (`gramGlass(Capsule())`).
struct PaneHeaderCapsule<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 0) { content() }
            .padding(.horizontal, 2)
            .gramGlass(Capsule())
    }
}

/// Refresh the active surface; terminal callers reconnect, chat callers retain loaded history.
/// The arrow turns while a refresh runs: that is the only sign of one (Jerry, 31 Dec).
struct PaneHeaderRefreshButton: View {
    let identifier: String
    var refreshing = false
    let action: () -> Void

    var body: some View {
        Button {
            AppHaptics.impact(.light)
            action()
        } label: {
            TurningRefreshArrow(turning: refreshing)
                .foregroundStyle(Palette.text)
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.barIcon)
        .hoverEffect(.highlight)
        .disabled(refreshing)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(refreshing ? "Refreshing" : "Refresh")
        .help("Refresh")
    }
}

/// The refresh arrow, at `Spinner`'s pace while `turning`. It goes one whole turn at a time, so
/// it always comes to rest upright, and a refresh that is over at once still shows one turn.
private struct TurningRefreshArrow: View {
    let turning: Bool
    @State private var turns = 0
    @Environment(\.statusMotion) private var statusMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let period = Spinner.period(reduceMotion: reduceMotion)
        let moves = turning && Spinner.turns(statusMotion: statusMotion, testsHoldStill: UITestMotion.off)
        Image(systemName: "arrow.clockwise")
            .font(.system(size: 15, weight: .medium))
            .animation(.linear(duration: period)) {
                $0.rotationEffect(.degrees(Double(turns) * 360))
            }
            .geometryGroup()
            .task(id: moves) {
                guard moves else { return }
                repeat {
                    turns += 1
                    try? await Task.sleep(for: .seconds(period))
                } while !Task.isCancelled
            }
    }
}

/// The ⋯ menu's label. While this agent's notifications are off it shows a struck bell in
/// amber, so the state reads at a glance without opening the menu.
struct PaneActionsMenuLabel: View {
    let notificationsOff: Bool
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: notificationsOff ? "bell.slash" : "ellipsis")
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(notificationsOff ? Palette.waiting : Palette.text)
            .contentTransition(AppMotion.symbolReplace(reduceMotion: reduceMotion))
            .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: notificationsOff)
            .frame(width: 40, height: 44)
            .contentShape(Rectangle())
            .modifier(BarIconPressLook(pressed: pressed))
            .onChange(of: notificationsOff) { _, _ in AppHaptics.impact(.light) }
    }
}

/// The ⋯ menu's entries that the owner's and the guest's page share.
@MainActor
enum PaneActionsMenuItems {
    /// Copy screen / Copy recent output: the pane's text as `agent.read` returns it, onto the
    /// pasteboard.
    static func copySection(client: HerdrClient, paneID: String) -> UIMenu {
        UIMenu(options: .displayInline, children: [
            UIAction.entry("Copy screen", systemImage: "doc.on.doc") {
                Task {
                    if let out = try? await client.read(pane: paneID, source: .visible, format: .text) {
                        UIPasteboard.general.string = out.text
                    }
                }
            },
            UIAction.entry("Copy recent output", systemImage: "doc.on.clipboard") {
                Task {
                    if let out = try? await client.read(pane: paneID, source: .recentUnwrapped, format: .text) {
                        UIPasteboard.general.string = out.text
                    }
                }
            },
        ])
    }

    /// Text size: Increase, Decrease and Reset of the page's own text size.
    static func textSizeSection(increaseID: String, decreaseID: String,
                                onIncrease: @escaping () -> Void,
                                onDecrease: @escaping () -> Void,
                                onReset: @escaping () -> Void) -> UIMenu {
        UIMenu(title: "Text size", options: .displayInline, children: [
            UIAction.entry("Increase", systemImage: "textformat.size.larger", identifier: increaseID,
                           action: onIncrease),
            UIAction.entry("Decrease", systemImage: "textformat.size.smaller", identifier: decreaseID,
                           action: onDecrease),
            UIAction.entry("Reset", systemImage: "arrow.counterclockwise", action: onReset),
        ])
    }

    /// Chat: Show/Hide details, and agent messages folded or in full.
    static func chatEntries(showDetails: Binding<Bool>, foldAgentMessages: Binding<Bool>) -> [UIMenuElement] {
        let details = showDetails.wrappedValue
        let folded = foldAgentMessages.wrappedValue
        return [
            UIAction.entry(details ? "Hide details" : "Show details",
                           systemImage: details ? "text.line.first.and.arrowtriangle.forward" : "list.bullet",
                           identifier: "chat-toggle-details") { showDetails.wrappedValue.toggle() },
            UIAction.entry(folded ? "Show agent messages in full" : "Fold agent messages",
                           systemImage: folded ? "bubble.left.and.bubble.right" : "text.bubble",
                           identifier: "chat-toggle-fold-agent-messages") { foldAgentMessages.wrappedValue.toggle() },
        ]
    }
}

/// What the capsule at the top of a terminal shows (see `TerminalHistoryCapsule`).
enum TerminalHistoryPaging: Equatable {
    case hidden
    /// Older history exists above the top and nothing is loading: tap to load a page.
    case offered
    case loading
}

/// Shown at the top of the terminal while it is within a screen of the top of its history
/// and older history exists. Loading, it is a status in the words and ink of Gram's "Loading
/// older messages…" sentinel, and touches pass through to the terminal, which keeps scrolling
/// underneath. Otherwise it is a "Load earlier output" control, Chat's Retry for a terminal:
/// the way to the next page when no scroll will reach it (a wheel resting at the top, a pane
/// too short to scroll, keyboard or VoiceOver). Same surface capsule in both states, so the
/// switch does not jump.
struct TerminalHistoryCapsule: View {
    let state: TerminalHistoryPaging
    /// Identifier prefix: `<prefix>-history-loading` and `<prefix>-load-earlier`.
    var identifierPrefix = "terminal"
    let loadEarlier: () -> Void

    @ViewBuilder var body: some View {
        switch state {
        case .hidden:
            EmptyView()
        case .loading:
            capsule {
                Spinner(diameter: 12, lineWidth: 1.5).foregroundStyle(Palette.textFaint)
                Text("Loading earlier output…")
            }
            .foregroundStyle(Palette.textFaint)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("\(identifierPrefix)-history-loading")
        case .offered:
            Button(action: loadEarlier) {
                capsule {
                    Image(systemName: "arrow.up.to.line").font(.system(size: 11, weight: .semibold))
                    Text("Load earlier output")
                }
                .foregroundStyle(Palette.textDim)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Load earlier output"))
            .accessibilityIdentifier("\(identifierPrefix)-load-earlier")
        }
    }

    private func capsule<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) { content() }
            .font(Typography.app(12))
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(Palette.surface).clipShape(Capsule())
            .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 1))
            .padding(.top, 8)
    }
}

/// The ground fade behind the pane's floating header, as on desktop: 82 % ground at the top,
/// 46 % by 58 %, clear at the foot, running 22 pt below the controls so the rows passing
/// under them soften instead of meeting a hard edge.
struct PaneHeaderFade: View {
    let ground: Color

    var body: some View {
        LinearGradient(
            stops: [
                .init(color: ground.opacity(0.82), location: 0),
                .init(color: ground.opacity(0.46), location: 0.58),
                .init(color: ground.opacity(0), location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .padding(.bottom, -22)
    }
}
