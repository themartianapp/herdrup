import HerdrKit
import SwiftUI

/// What the agent's helpers wrote to it, as one card: each helper with the last it said and
/// whether it still works; a press shows all it wrote (owner 2026-12-30).
struct ChatHelperTeamView: View {
    let team: HelperTeamRow
    let states: [String: TranscriptSubagentStatus]
    /// The chat is the agent's own; in a helper's chat the writers are other agents.
    let ownHelpers: Bool
    let expanded: Set<String>
    let onToggle: (HelperTeamMember) -> Void
    let menu: (String) -> [StableMenuItem]

    private static let tile: CGFloat = 32

    @Environment(\.chatTextScale) private var textScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.bottom, DesignTokens.Space.stackMedium)
            ForEach(team.helpers) { helper in
                Rectangle().fill(Palette.hairline).frame(height: DesignTokens.Size.hairline)
                row(helper)
            }
        }
        .padding(EdgeInsets(top: DesignTokens.Space.stackLarge, leading: DesignTokens.Space.stackLarge,
                            bottom: DesignTokens.Space.stackSmall, trailing: DesignTokens.Space.stackLarge))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.card).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
            .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-helpers")
    }

    private var header: some View {
        let count = team.helpers.count
        let working = states.values.filter(\.isRunning).count
        return HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
            Text("\(count) \(ownHelpers ? "helper" : "agent")\(count == 1 ? "" : "s")")
                .font(Typography.app(14 * textScale, .semibold)).foregroundStyle(Palette.text)
            if working > 0 {
                Text("\(working) working").font(Typography.app(14 * textScale)).foregroundStyle(Palette.textDim)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func row(_ helper: HelperTeamMember) -> some View {
        let open = helper.isOpen(in: expanded)
        let state = states[helper.name] ?? .unknown
        let time = helper.messages.last.flatMap { ChatNoteStyle.shortTime($0.tsMs) }
        let line = open ? "" : Self.line(helper.messages.last?.text ?? "")
        VStack(alignment: .leading, spacing: 0) {
            Button { onToggle(helper) } label: {
                HStack(spacing: DesignTokens.Space.stackLarge) {
                    AgentInitialTile(name: helper.name, size: Self.tile)
                        .overlay(alignment: .bottomTrailing) { badge(state).offset(x: 4, y: 4) }
                    VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
                            Text(helper.name)
                                .font(Typography.app(14 * textScale, .semibold)).foregroundStyle(Palette.text)
                                .lineLimit(1).truncationMode(.tail)
                            if let time {
                                Text(time)
                                    .font(Typography.app(12 * textScale)).monospacedDigit()
                                    .foregroundStyle(Palette.textFaint)
                                    .fixedSize()
                            }
                        }
                        if !line.isEmpty {
                            Text(line)
                                .font(Typography.app(14 * textScale)).foregroundStyle(Palette.textDim)
                                .lineLimit(1).truncationMode(.tail)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    ChatFoldChevron(open: open)
                }
                .frame(minHeight: 56)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel([helper.name, Self.word(state), time, line.isEmpty ? nil : line]
                .compactMap { $0 }.joined(separator: ", "))
            .accessibilityValue(open ? "Open" : "Closed")
            .accessibilityHint(open ? "Hides its messages" : "Shows its messages")
            .accessibilityIdentifier("chat-helper")
            if open {
                VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
                    ForEach(helper.messages) { message in
                        VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                            // The time above is the last message's; the ones before it say their own.
                            if helper.messages.count > 1, let time = ChatNoteStyle.shortTime(message.tsMs) {
                                Text(time)
                                    .font(Typography.app(12 * textScale)).monospacedDigit()
                                    .foregroundStyle(Palette.textFaint)
                            }
                            ChatMarkdownView(markdown: message.text, parseImages: false)
                                .environment(\.chatInsideCard, true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .stableContextMenu { menu(message.text) }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("chat-helper-message")
                    }
                }
                .padding(.leading, Self.tile + DesignTokens.Space.stackLarge)
                .padding(.bottom, DesignTokens.Space.stackLarge)
                .transition(AppMotion.opacityTransition)
            }
        }
        .clipped()
        .modifier(ChatBubbleFadeModifier(shownFull: open))
    }

    /// Turning: it works. A tick: finished. "!": failed. None when nothing says how it is.
    @ViewBuilder
    private func badge(_ state: TranscriptSubagentStatus) -> some View {
        if state == .running || state == .completed || state == .failed {
            ZStack {
                Circle().fill(Palette.surface)
                switch state {
                case .running: TurningRing(color: Palette.working, diameter: 10, lineWidth: 2)
                case .completed:
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Palette.textDim)
                default:
                    Image(systemName: "exclamationmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Palette.text)
                }
            }
            .frame(width: 16, height: 16)
            .transition(AppMotion.badgeTransition(reduceMotion: reduceMotion))
            .accessibilityHidden(true)
        }
    }

    private static func word(_ state: TranscriptSubagentStatus) -> String? {
        switch state {
        case .running: return "still working"
        case .completed: return "finished"
        case .failed: return "failed"
        case .aborted: return "stopped"
        case .unknown: return nil
        }
    }

    /// A message in one line, without its Markdown.
    static func line(_ text: String) -> String {
        ChatMessageText.plain(String(text.prefix(600)))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// The quiet chevron of a line that folds: right when closed, down when open.
struct ChatFoldChevron: View {
    static let width: CGFloat = 12

    let open: Bool
    var color = Palette.textDim
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: Self.width, height: Self.width)
            .rotationEffect(.degrees(open ? 90 : 0))
            .animation(AgentFolderMotion.chevron(reduceMotion: reduceMotion), value: open)
            .accessibilityHidden(true)
    }
}
