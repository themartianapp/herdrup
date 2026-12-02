import SwiftUI

/// The glass circle that returns a scrolled-back reader to the newest content, bottom-centre
/// over the chat or the terminal. Shown only while the reader is away from the tail. An
/// overlay, not a gesture: only the circle hit-tests, so touches elsewhere reach the content.
/// The Chat also shows a smaller one in its bottom-right corner, the up arrow to the owner's
/// previous message.
struct JumpToLatestButton: View {
    let label: String
    let identifier: String
    /// The regular glass, for dense, high-contrast terminal text that clear glass would pass
    /// through almost unchanged. Chat keeps the clear glass over its softer prose.
    var regularGlass = false
    var systemImage = "arrow.down"
    /// The jump is still finding its target (the up arrow loading older pages): a spinner
    /// replaces the arrow.
    var busy = false
    /// The visible circle. The tap area stays 44 pt whatever the size.
    var diameter: CGFloat = 44
    let action: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tapCount = 0

    var body: some View {
        Button {
            tapCount += 1
            action()
        } label: {
            Group {
                if busy {
                    Spinner().foregroundStyle(Palette.text)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: DesignTokens.Size.icon * diameter / 44, weight: .medium))
                        .foregroundStyle(Palette.text)
                }
            }
            .frame(width: diameter, height: diameter)
            .modifier(GlassCircle(regular: regularGlass, reduceTransparency: reduceTransparency))
            .frame(width: max(44, diameter), height: max(44, diameter))
            .contentShape(Circle())
        }
        .buttonStyle(JumpPillPressStyle(reduceMotion: reduceMotion))
        .sensoryFeedback(.impact(weight: .light), trigger: tapCount)
        .accessibilityLabel(label)
        .help(label)
        .accessibilityValue(busy ? "Loading earlier messages" : "")
        .accessibilityIdentifier(identifier)
    }

    private struct JumpPillPressStyle: ButtonStyle {
        let reduceMotion: Bool
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .scaleEffect(configuration.isPressed && !reduceMotion && AppMotion.allowed ? 0.92 : 1)
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(AppMotion.press(reduceMotion: reduceMotion), value: configuration.isPressed)
        }
    }

    private struct GlassCircle: ViewModifier {
        let regular: Bool
        let reduceTransparency: Bool
        @ViewBuilder func body(content: Content) -> some View {
            if reduceTransparency {
                content.background(Palette.surfaceRaised, in: Circle())
            } else if #available(iOS 26.0, *) {
                content.glassEffect((regular ? Glass.regular : Glass.clear).interactive(), in: Circle())
            } else {
                content.background(regular ? Material.regularMaterial : Material.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(Palette.hairline, lineWidth: 1))
            }
        }
    }
}
