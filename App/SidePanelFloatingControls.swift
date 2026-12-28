import HerdrKit
import SwiftUI

private typealias Space = DesignTokens.Space
private typealias Size = DesignTokens.Size
private typealias TypeStyle = DesignTokens.Text

/// Floating capsule bar of viewer-specific controls at the bottom of the side panel
/// (SPEC-step2.md §4, v2-A.png). Only rendered when the active viewer reports controls.
struct SidePanelFloatingControls: View {
    let controls: [ViewerControl]

    var body: some View {
        if !controls.isEmpty {
            HStack(spacing: Space.stackSmall) {
                ForEach(controls) { control in
                    controlItem(control)
                }
            }
            .padding(.horizontal, Space.stackLarge)
            .padding(.vertical, Space.stackSmall)
            .background(Palette.surfaceRaised, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Palette.hairline, lineWidth: Size.hairline)
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("side-panel-floating-controls")
        }
    }

    @ViewBuilder
    private func controlItem(_ control: ViewerControl) -> some View {
        if control.icon.isEmpty, let value = control.value {
            Text(value)
                .font(Typography.app(TypeStyle.PillDetail.size, .medium))
                .foregroundStyle(Palette.text)
                .monospacedDigit()
                .lineLimit(1)
                .padding(.horizontal, Space.stackSmall)
                .accessibilityLabel(control.label)
                .accessibilityIdentifier("side-panel-control-" + control.id)
        } else {
            Button {
                control.run()
            } label: {
                HStack(spacing: Space.stackSmall) {
                    if !control.icon.isEmpty {
                        Image(systemName: control.icon)
                            .font(.system(size: Size.icon - 2, weight: .medium))
                    }
                    if let value = control.value, !value.isEmpty {
                        Text(value)
                            .font(Typography.app(TypeStyle.PillDetail.size, .medium))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(control.disabled ? Palette.textFaint : Palette.text)
                .frame(minWidth: Size.control, minHeight: Size.control)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(control.disabled)
            .accessibilityLabel(control.label)
            .accessibilityIdentifier("side-panel-control-" + control.id)
        }
    }
}
