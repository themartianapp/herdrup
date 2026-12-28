import HerdrKit
import SwiftUI

private typealias Space = DesignTokens.Space
private typealias Size = DesignTokens.Size
private typealias TypeStyle = DesignTokens.Text

/// The "Made in this chat" start page opened by `+` in the side panel (SPEC-step2.md §4, v2-H.png).
/// Shows a two-column grid of files made in this chat (collapsing to one column at accessibility
/// text sizes), followed by a flat hairline-separated "Open something else" list.
struct SidePanelStartPage: View {
    let files: [ChatFile]
    let showHeadingInBody: Bool
    let isLoading: Bool
    let onOpenFile: (ChatFile) -> Void
    let onOpenTool: (ChatTool) -> Void
    var showsBrowser: Bool = false
    var onOpenBrowser: () -> Void = {}
    var sites: [SiteInfo] = []
    var onOpenSite: (SiteInfo) -> Void = { _ in }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var columns: [GridItem] {
        if dynamicTypeSize.isAccessibilitySize {
            return [GridItem(.flexible(), spacing: Space.stackLarge)]
        }
        return [
            GridItem(.flexible(), spacing: Space.stackLarge),
            GridItem(.flexible(), spacing: Space.stackLarge),
        ]
    }

    var body: some View {
        let now = Date()
        ScrollView {
            VStack(alignment: .leading, spacing: Space.stackLarge) {
                if showHeadingInBody {
                    Text("Made in this chat")
                        .font(Typography.app(TypeStyle.BarTitle.size, .semibold))
                        .foregroundStyle(Palette.text)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("side-panel-start-heading")
                }

                if files.isEmpty {
                    if isLoading {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, Space.screenInset)
                    } else {
                        Text("Files the agent makes show up here.")
                            .font(Typography.app(TypeStyle.Empty.size))
                            .foregroundStyle(Palette.textDim)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, Space.stackMedium)
                            .accessibilityIdentifier("side-panel-start-empty")
                    }
                } else {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: Space.screenInset) {
                        ForEach(files) { file in
                            fileCard(file, now: now)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("side-panel-files-grid")
                }

                if !sites.isEmpty {
                    runningSitesSection
                }

                openSomethingElseSection
            }
            .padding(.horizontal, Space.screenInset)
            .padding(.top, Space.stackLarge)
            .padding(.bottom, Space.screenInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.ground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("side-panel-start-page")
    }

    private func fileCard(_ file: ChatFile, now: Date) -> some View {
        let subtitle = file.startPageSubtitle(now: now)
        #if DEBUG
        let previewData = SidePanelFixture.current?.preloadedData(for: file)
        #else
        let previewData: Data? = nil
        #endif
        return Button {
            onOpenFile(file)
        } label: {
            VStack(alignment: .leading, spacing: Space.stackSmall) {
                ChatFileThumbnail(file: file, style: .tile, data: previewData)
                VStack(alignment: .leading, spacing: Space.stackTight) {
                    Text(file.title)
                        .font(Typography.app(TypeStyle.PillName.size, .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .multilineTextAlignment(.leading)
                    Text(subtitle)
                        .font(Typography.app(TypeStyle.PillDetail.size))
                        .foregroundStyle(Palette.textDim)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(file.title), \(subtitle)")
        .accessibilityIdentifier("side-panel-file-" + file.id)
    }

    private var runningSitesSection: some View {
        VStack(alignment: .leading, spacing: Space.stackSmall) {
            Text("Running on this machine")
                .font(Typography.app(TypeStyle.PillDetail.size, .medium))
                .foregroundStyle(Palette.textDim)
                .padding(.top, Space.stackMedium)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 0) {
                ForEach(Array(sites.enumerated()), id: \.element.id) { index, site in
                    siteRow(site, showDivider: index < sites.count - 1)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("side-panel-running-sites")
        }
    }

    private func siteRow(_ site: SiteInfo, showDivider: Bool) -> some View {
        VStack(spacing: 0) {
            Button {
                onOpenSite(site)
            } label: {
                HStack(spacing: Space.avatarGap) {
                    Circle()
                        .fill(Palette.done)
                        .frame(width: Size.statusDot, height: Size.statusDot)
                        .frame(width: Size.icon + Space.stackSmall, alignment: .center)
                    VStack(alignment: .leading, spacing: Space.stackTight) {
                        Text(site.hostLabel)
                            .font(Typography.machine(TypeStyle.CardTitle.size))
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                        if let process = site.process, !process.isEmpty {
                            Text(process)
                                .font(Typography.app(TypeStyle.PillDetail.size))
                                .foregroundStyle(Palette.textDim)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: TypeStyle.PillDetail.size, weight: .medium))
                        .foregroundStyle(Palette.textDim)
                }
                .frame(minHeight: Size.disclosureRow)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(site.hostLabel)")
            .accessibilityIdentifier("side-panel-site-\(site.port)")

            if showDivider {
                Rectangle()
                    .fill(Palette.hairlineQuiet)
                    .frame(height: Size.hairline)
            }
        }
    }

    private var openSomethingElseSection: some View {
        VStack(alignment: .leading, spacing: Space.stackSmall) {
            Text("Open something else")
                .font(Typography.app(TypeStyle.PillDetail.size, .medium))
                .foregroundStyle(Palette.textDim)
                .padding(.top, Space.stackMedium)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 0) {
                if showsBrowser {
                    toolRow(title: "Browser", icon: "globe", id: "side-panel-open-browser") {
                        onOpenBrowser()
                    }
                }
                toolRow(title: "Files", icon: "folder", id: "side-panel-open-files") {
                    onOpenTool(.files)
                }
                toolRow(title: "Your messages", icon: "clock.arrow.circlepath", id: "side-panel-open-prompts") {
                    onOpenTool(.prompts)
                }
                toolRow(title: "Terminal", icon: "terminal", id: "side-panel-open-terminal", showDivider: false) {
                    onOpenTool(.terminal)
                }
            }
        }
    }

    private func toolRow(
        title: String,
        icon: String,
        id: String,
        showDivider: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: Space.avatarGap) {
                    Image(systemName: icon)
                        .font(.system(size: Size.icon, weight: .medium))
                        .foregroundStyle(Palette.textDim)
                        .frame(width: Size.icon + Space.stackSmall, alignment: .center)
                    Text(title)
                        .font(Typography.app(TypeStyle.CardTitle.size, .regular))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: Size.disclosureRow)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(id)

            if showDivider {
                Rectangle()
                    .fill(Palette.hairlineQuiet)
                    .frame(height: Size.hairline)
            }
        }
    }
}
