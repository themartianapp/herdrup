import HerdrKit
import SwiftUI

// Seam file owned by the viewers helper (SPEC-step2.md §3).
// Stub viewer and thumbnail for the side panel; on merge the viewers helper's copy wins.

private typealias Space = DesignTokens.Space
private typealias Size = DesignTokens.Size
private typealias Radius = DesignTokens.Radius
private typealias TypeStyle = DesignTokens.Text

/// Stub `ChatFileViewer` implementing the SPEC-step2.md §3 seam:
/// `ChatFileViewer(file:controls:)` reports its contextual bottom controls through `controls`.
struct ChatFileViewer: View {
    let file: ChatFile
    @Binding var controls: [ViewerControl]

    @State private var page = 1
    @State private var zoomPercent = 100
    private let pageCount = 2

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.stackLarge) {
                HStack(spacing: Space.stackMedium) {
                    Image(systemName: file.kind.systemImage)
                        .font(.system(size: Size.icon, weight: .medium))
                        .foregroundStyle(Palette.brand)
                        .frame(width: Size.control, height: Size.control)
                        .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.tile, style: .continuous))
                    VStack(alignment: .leading, spacing: Space.stackTight) {
                        Text(file.title)
                            .font(Typography.app(TypeStyle.BarTitle.size, .semibold))
                            .foregroundStyle(Palette.text)
                            .lineLimit(2)
                        Text(file.path)
                            .font(Typography.machine(TypeStyle.CardSubtitle.size))
                            .foregroundStyle(Palette.textDim)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }

                Rectangle()
                    .fill(Palette.hairlineQuiet)
                    .frame(height: Size.hairline)

                VStack(alignment: .leading, spacing: Space.stackMedium) {
                    Text(file.kind.displayLabel)
                        .font(Typography.microLabel)
                        .tracking(TypeStyle.MicroLabel.tracking)
                        .textCase(.uppercase)
                        .foregroundStyle(Palette.textFaint)

                    if file.kind == .pdf {
                        Text("Page \(page) of \(pageCount) · \(zoomPercent)%")
                            .font(Typography.app(TypeStyle.PillDetail.size))
                            .foregroundStyle(Palette.textDim)
                            .monospacedDigit()
                    } else if let size = file.size, size > 0 {
                        Text("\(file.mime) · \(ChatPreviewFooter.formatBytes(size))")
                            .font(Typography.machine(TypeStyle.CardSubtitle.size))
                            .foregroundStyle(Palette.textDim)
                    } else {
                        Text(file.mime)
                            .font(Typography.machine(TypeStyle.CardSubtitle.size))
                            .foregroundStyle(Palette.textDim)
                    }
                }
                .padding(Space.screenInset)
                .frame(maxWidth: .infinity, minHeight: 220, alignment: .topLeading)
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                        .strokeBorder(Palette.hairline, lineWidth: Size.hairline)
                )
            }
            .padding(Space.screenInset)
            .padding(.bottom, Size.tabBar + Space.screenInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.ground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-file-viewer")
        .onAppear { publishControls() }
        .onChange(of: file.id) { _, _ in
            page = 1
            zoomPercent = 100
            publishControls()
        }
        .onChange(of: page) { _, _ in publishControls() }
        .onChange(of: zoomPercent) { _, _ in publishControls() }
        .onDisappear { controls = [] }
    }

    private func publishControls() {
        switch file.kind {
        case .pdf, .slides:
            controls = [
                ViewerControl(
                    id: "prev-page",
                    label: "Previous page",
                    icon: "chevron.left",
                    disabled: page <= 1,
                    run: { page = max(1, page - 1) }
                ),
                ViewerControl(
                    id: "page-indicator",
                    label: "Page \(page) of \(pageCount)",
                    icon: "",
                    value: "\(page) of \(pageCount)",
                    disabled: true,
                    run: {}
                ),
                ViewerControl(
                    id: "next-page",
                    label: "Next page",
                    icon: "chevron.right",
                    disabled: page >= pageCount,
                    run: { page = min(pageCount, page + 1) }
                ),
                ViewerControl(
                    id: "zoom",
                    label: "Zoom",
                    icon: "plus.magnifyingglass",
                    run: { zoomPercent = zoomPercent >= 150 ? 100 : zoomPercent + 25 }
                ),
            ]
        case .image:
            controls = [
                ViewerControl(
                    id: "zoom-out",
                    label: "Zoom out",
                    icon: "minus.magnifyingglass",
                    disabled: zoomPercent <= 50,
                    run: { zoomPercent = max(50, zoomPercent - 25) }
                ),
                ViewerControl(
                    id: "zoom-level",
                    label: "\(zoomPercent) percent",
                    icon: "",
                    value: "\(zoomPercent)%",
                    disabled: true,
                    run: {}
                ),
                ViewerControl(
                    id: "zoom-in",
                    label: "Zoom in",
                    icon: "plus.magnifyingglass",
                    disabled: zoomPercent >= 200,
                    run: { zoomPercent = min(200, zoomPercent + 25) }
                ),
            ]
        default:
            controls = []
        }
    }
}

/// Stub `ChatFileThumbnail` implementing the SPEC-step2.md §3 seam:
/// neutral card thumbnail for the "Made in this chat" start page grid.
struct ChatFileThumbnail: View {
    let file: ChatFile

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .fill(Palette.surface)

            VStack(spacing: Space.stackMedium) {
                Image(systemName: file.kind.systemImage)
                    .font(.system(size: Size.avatarGlyphPhone, weight: .medium))
                    .foregroundStyle(Palette.textDim)
                Text(file.kind.displayLabel)
                    .font(Typography.microLabel)
                    .tracking(TypeStyle.MicroLabel.tracking)
                    .textCase(.uppercase)
                    .foregroundStyle(Palette.textFaint)
                    .lineLimit(1)
            }
            .padding(Space.stackLarge)
        }
        .aspectRatio(16 / 10, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: Size.hairline)
        )
        .accessibilityHidden(true)
    }
}
