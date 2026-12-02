import SwiftUI

// List rows and their first-load shapes (owner approval 2026-11-30, shadcn-compare proposed
// collapsible and skeleton pages; desktop components/lists.css and skeleton.ts). Built from
// DesignSystem's `Skeleton` and tokens only.

/// A full-width row on the ground (a roster disclosure row): held, a `surfaceRaised` pill at
/// `Radius.selection` inside the selection inset, as the selected agent row's. Hover is the
/// iPadOS pointer's (`.hoverEffect` at the call site).
struct ListRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(ListRowPressLook(pressed: configuration.isPressed))
    }
}

private struct ListRowPressLook: ViewModifier {
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.selection, style: .continuous)
                    .fill(Palette.surfaceRaised)
                    .padding(.horizontal, DesignTokens.Size.selectionInset)
                    .opacity(pressed ? 1 : 0)
            }
            .animation(AppMotion.press(reduceMotion: reduceMotion), value: pressed)
    }
}

extension ButtonStyle where Self == ListRowButtonStyle {
    /// `.buttonStyle(.listRow)`: see `ListRowButtonStyle`.
    static var listRow: ListRowButtonStyle { ListRowButtonStyle() }
}

/// A skeleton shape a share (`fraction`) of the width offered, `height` tall, placed at
/// `alignment` in that width: `SkeletonBlock`'s fill at `radius`. Hidden from VoiceOver; put it
/// in a `Skeleton`, which names what is loading.
struct SkeletonLine: View {
    let fraction: CGFloat
    let height: CGFloat
    var radius: CGFloat = DesignTokens.Radius.badgeSquare
    var alignment: Alignment = .leading

    var body: some View {
        GeometryReader { geometry in
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Palette.surfaceRaised)
                .frame(width: geometry.size.width * fraction, height: height)
                .frame(width: geometry.size.width, alignment: alignment)
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// The agents list while `agent.list` has not answered: agent rows as an avatar disc, a name
/// line and a preview line, at the rows' own metrics (`card(_:)` in the roster), so nothing
/// moves when the rows land. `sidebar` picks the iPad/Mac sidebar's metrics.
struct AgentRowsSkeleton: View {
    let sidebar: Bool
    var rows = 3

    /// Name and preview widths, repeating every three rows (desktop `.sk-row`).
    private static let shares: [(name: CGFloat, preview: CGFloat)] = [(0.4, 0.8), (0.55, 0.65), (0.3, 0.75)]

    var body: some View {
        let avatar = sidebar ? DesignTokens.Size.avatarSidebar : DesignTokens.Size.avatarPhone
        let height = (sidebar ? DesignTokens.Size.agentRow : DesignTokens.Size.agentRowPhone) * max(1, Typography.scale)
        let name = (sidebar ? DesignTokens.Text.RowName.size : DesignTokens.Text.RowNamePhone.size) * Typography.scale
        let preview = (sidebar ? DesignTokens.Text.RowPreview.size : DesignTokens.Text.RowPreviewPhone.size) * Typography.scale
        Skeleton(label: "Loading agents") {
            VStack(spacing: 0) {
                ForEach(0..<rows, id: \.self) { index in
                    let share = Self.shares[index % Self.shares.count]
                    HStack(spacing: DesignTokens.Space.avatarGap) {
                        SkeletonBlock(width: avatar, height: avatar, circle: true)
                        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
                            SkeletonLine(fraction: share.name, height: name)
                            SkeletonLine(fraction: share.preview, height: preview)
                        }
                    }
                    .padding(.leading, DesignTokens.Space.rowLead)
                    .padding(.trailing, DesignTokens.Space.rowTrail)
                    .frame(height: height)
                }
            }
        }
    }
}

/// The folder browser while a folder lists: its rows as a glyph and a name line, at the rows'
/// metrics (`FolderBrowser.folderRow`).
struct FolderRowsSkeleton: View {
    var rows = 6

    private static let shares: [CGFloat] = [0.4, 0.55, 0.3]

    var body: some View {
        Skeleton(label: "Loading folders") {
            VStack(spacing: 0) {
                ForEach(0..<rows, id: \.self) { index in
                    HStack(spacing: DesignTokens.Space.stackLarge) {
                        SkeletonBlock(width: DesignTokens.Size.icon, height: DesignTokens.Size.icon)
                        SkeletonLine(fraction: Self.shares[index % Self.shares.count],
                                     height: DesignTokens.Text.RowPreview.size)
                    }
                    .padding(.horizontal, DesignTokens.Space.screenInset)
                    .frame(minHeight: DesignTokens.Size.topBarRow)
                }
            }
        }
    }
}

/// Gram's feed while its first page loads: two incoming bubbles beside the sender's avatar disc
/// and one sent bubble on the right, at the foot of the space offered, where the newest
/// messages land (desktop `gramSkeleton`).
struct GramFeedSkeleton: View {
    /// (mine, share of the width) for each bubble, oldest first.
    private static let bubbles: [(mine: Bool, share: CGFloat)] = [(false, 0.45), (false, 0.3), (true, 0.35)]

    var body: some View {
        Skeleton(label: "Loading messages") {
            VStack(spacing: DesignTokens.Space.stackLarge) {
                ForEach(0..<Self.bubbles.count, id: \.self) { index in
                    let bubble = Self.bubbles[index]
                    HStack(alignment: .bottom, spacing: DesignTokens.Space.stackMedium) {
                        if !bubble.mine {
                            SkeletonBlock(width: GramBubble.avatarSize, height: GramBubble.avatarSize, circle: true)
                        }
                        SkeletonLine(fraction: bubble.share, height: DesignTokens.Size.control,
                                     radius: DesignTokens.Radius.group,
                                     alignment: bubble.mine ? .trailing : .leading)
                    }
                }
            }
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.bottom, DesignTokens.Space.stackLarge)
            .frame(maxWidth: GramBubble.columnCap)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }
}

/// A chat's first page while it loads: one sent bubble on the right, then a reply's lines on
/// the left, from the top (desktop `chatSkeleton`).
struct ChatSkeleton: View {
    private static let lines: [CGFloat] = [0.9, 0.75, 0.5]

    var body: some View {
        Skeleton(label: "Loading the conversation") {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
                SkeletonLine(fraction: 0.45, height: DesignTokens.Size.control,
                             radius: DesignTokens.Radius.group, alignment: .trailing)
                VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
                    ForEach(0..<Self.lines.count, id: \.self) { index in
                        SkeletonLine(fraction: Self.lines[index], height: DesignTokens.Text.RowPreview.size)
                    }
                }
            }
            .padding(DesignTokens.Space.rowLead)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}
