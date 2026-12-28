import HerdrKit
import os
import SwiftUI
import UIKit

private let liveBrowserLog = Logger(subsystem: "herdrup", category: "live-browser")

private typealias Space = DesignTokens.Space
private typealias Size = DesignTokens.Size
private typealias Radius = DesignTokens.Radius
private typealias TypeStyle = DesignTokens.Text

/// Step 4 Live Browser tab inside the side panel (`herdrup#1554`, `herdrup#1555`, `v2-W.png`).
///
/// Supports:
/// - Local agent dev servers discovered via `site.list` / `site.list_changed` and proxied through
///   a per-tab `127.0.0.1:<ephemeral>` `SiteLoopbackBridge` (`SPEC-step3-4` §9.11).
/// - Owner-entered `localhost:PORT` addresses via `site.open_port` (`SPEC-step3-4` §8.4).
/// - Public websites in a clean `.nonPersistent()` `WKWebView` isolated from Safari and the app.
/// - Visible "Opened by <agent>" banner whenever an agent opens a page (`pane.tool_requested`).
/// - Automatic recovery after switching networks (`NWPathMonitor` + `dropReusedSessionForNetworkSwitch`).
/// - Comment mode with touch and Apple Pencil (`CommentTouchCaptureView` + `CommentPopoverOverlay`).
struct LiveBrowserView: View {
    let client: HerdrClient
    let paneID: String
    let isGuest: Bool
    @Binding var requestedURL: String?
    @Binding var requestedSite: SiteInfo?
    @Binding var openedByAgent: String?
    @Binding var shareURL: URL?
    let onSendComment: ((_ text: String, _ attachments: [CommentAttachment]) -> Void)?

    private struct AgentURLPrompt: Equatable {
        let agentName: String
        let rawInput: String
        let displayTarget: String
    }

    private struct StoppedSiteState: Equatable {
        let port: Int
        let hostLabel: String
        let path: String
        let wasOwnerPort: Bool
    }

    @State private var webController = LiveBrowserWebViewController()
    @State private var webViewSessionID = UUID()
    @State private var sites: [SiteInfo] = []
    @State private var activeSite: SiteInfo?
    @State private var stoppedSite: StoppedSiteState?
    @State private var pendingFormResubmission: URLRequest?
    @State private var bridge: SiteLoopbackBridge?
    @State private var addressText = ""
    @State private var addressError: String?
    @State private var externalRedirectURL: URL?
    @State private var pendingAgentURLPrompt: AgentURLPrompt?
    @State private var handledAgentURLs: Set<String> = []
    @State private var reconnectingNotice = false

    // Comment mode state (`herdrup#1555`).
    @State private var commentMode = false
    @State private var nonceTracker = CommentPickNonce()
    @State private var pendingTarget: PendingCommentTarget?
    @State private var pendingNote = ""
    @State private var draft = CommentDraft()
    @State private var showBatchPreview = false
    @State private var showingAddressEditor = false

    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            if let agentName = openedByAgent, !agentName.isEmpty {
                agentOpenedBanner(agentName)
            }

            addressBar

            if let prompt = pendingAgentURLPrompt {
                agentURLPromptRow(prompt)
            } else if let err = addressError {
                noticeRow(text: err, actionTitle: nil, action: nil)
            } else if reconnectingNotice {
                noticeRow(text: "Network switched — reconnecting to site…", actionTitle: "Reload") {
                    reloadAfterNetworkSwitch()
                }
            } else if let ext = externalRedirectURL,
                      let safeExt = SiteLoopbackPolicy.validatedExternalRedirectURL(ext.absoluteString) {
                noticeRow(
                    text: "Redirected to \(SiteLoopbackPolicy.externalRedirectDisplayLabel(safeExt))",
                    actionTitle: "Open in Safari"
                ) {
                    openURL(safeExt)
                    externalRedirectURL = nil
                }
            }

            Rectangle()
                .fill(Palette.hairlineQuiet)
                .frame(height: Size.hairline)

            GeometryReader { geo in
                ZStack(alignment: .bottom) {
                    webStage(containerSize: geo.size)

                    if commentMode && pendingTarget == nil {
                        CommentTouchCaptureView { rect, tapPoint, isDrag, _ in
                            handleOverlaySelection(rect: rect, tapPoint: tapPoint, isDrag: isDrag, in: geo.size)
                        }
                        .accessibilityIdentifier("live-browser-comment-overlay")
                    }

                    if let target = pendingTarget {
                        CommentPopoverOverlay(
                            target: target,
                            containerSize: geo.size,
                            noteText: $pendingNote,
                            stagedCount: draft.items.count,
                            autoFocus: !isFixtureMode,
                            onAddToBatch: { commitPendingComment(sendOrReview: false) },
                            onSendNow: { commitPendingComment(sendOrReview: true) },
                            onCancel: {
                                pendingTarget = nil
                                pendingNote = ""
                            }
                        )
                    }

                    floatingBar
                        .padding(.bottom, Space.screenInset)
                }
                .onChange(of: geo.size) { _, _ in
                    refreshPendingHighlightRect()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.ground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live-browser-view")
        .alert(
            "Send form again?",
            isPresented: Binding(
                get: { pendingFormResubmission != nil },
                set: { if !$0 { pendingFormResubmission = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) {
                pendingFormResubmission = nil
            }
            Button("Send again") {
                if let req = pendingFormResubmission {
                    pendingFormResubmission = nil
                    webController.approveNextFormResubmission(andLoad: req)
                }
            }
        } message: {
            Text("Reloading this page will submit the form again.")
        }
        .sheet(isPresented: $showBatchPreview) {
            CommentBatchPreviewSheet(
                draft: $draft,
                onSend: {
                    guard let onSendComment else { return }
                    let message = draft.formattedMessage()
                    let attachments = draft.attachments
                    showBatchPreview = false
                    draft.clear()
                    commentMode = false
                    nonceTracker.clear()
                    onSendComment(message, attachments)
                },
                onDismiss: { showBatchPreview = false }
            )
        }
        .task(id: paneID) {
            await initializeBrowser()
        }
        .onChange(of: requestedURL) { _, next in
            guard let next, !next.isEmpty else { return }
            addressText = next
            requestedURL = nil
            Task { await navigateToAddress(next, userInitiated: false) }
        }
        .onChange(of: requestedSite) { _, next in
            guard let next else { return }
            requestedSite = nil
            openedByAgent = nil
            Task { await connectToLocalSite(next, path: "/") }
        }
        .onChange(of: commentMode) { _, active in
            if !active {
                nonceTracker.clear()
                pendingTarget = nil
                pendingNote = ""
            }
        }
        .onDisappear {
            teardownBridge()
            shareURL = nil
        }
    }

    // MARK: - Subviews

    private func agentOpenedBanner(_ agentName: String) -> some View {
        HStack(spacing: Space.stackMedium) {
            Image(systemName: "sparkles")
                .font(.system(size: TypeStyle.CardSubtitle.size, weight: .medium))
                .foregroundStyle(Palette.brand)
            Text("Opened by \(agentName)")
                .font(Typography.app(TypeStyle.CardSubtitle.size, .medium))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button {
                openedByAgent = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: TypeStyle.MarkerPill.size, weight: .semibold))
                    .foregroundStyle(Palette.textDim)
                    .frame(width: Size.statusBadge, height: Size.statusBadge)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss banner")
        }
        .padding(.horizontal, Space.screenInset)
        .padding(.vertical, Space.stackSmall)
        .background(Palette.surface)
        .accessibilityIdentifier("live-browser-agent-banner")
    }

    private var addressBar: some View {
        HStack(spacing: Space.stackMedium) {
            if !sites.isEmpty {
                Menu {
                    ForEach(sites) { site in
                        Button {
                            openedByAgent = nil
                            Task { await connectToLocalSite(site, path: "/") }
                        } label: {
                            Label(site.hostLabel, systemImage: activeSite?.id == site.id ? "checkmark" : "globe")
                        }
                    }
                } label: {
                    HStack(spacing: Space.stackTight) {
                        Circle()
                            .fill(Palette.done)
                            .frame(width: Size.statusDot, height: Size.statusDot)
                        Text(activeSite?.hostLabel ?? "\(sites.count) local")
                            .font(Typography.machine(TypeStyle.CardSubtitle.size))
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, Space.stackMedium)
                    .padding(.vertical, Space.stackSmall)
                    .background(Palette.surfaceRaised, in: Capsule())
                }
                .accessibilityIdentifier("live-browser-site-picker")
            }

            HStack(spacing: Space.stackSmall) {
                Image(systemName: activeSite != nil ? "network" : "lock")
                    .font(.system(size: TypeStyle.CardSubtitle.size, weight: .medium))
                    .foregroundStyle(Palette.textDim)
                TextField("Address or localhost:port", text: $addressText)
                    .font(Typography.machine(TypeStyle.CardSubtitle.size))
                    .foregroundStyle(Palette.text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .onSubmit {
                        openedByAgent = nil
                        Task { await navigateToAddress(addressText, userInitiated: true) }
                    }
                    .accessibilityIdentifier("live-browser-address-field")
            }
            .padding(.horizontal, Space.stackLarge)
            .frame(minHeight: Size.control)
            .background(Palette.surface, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Palette.hairline, lineWidth: Size.hairline)
            )
        }
        .padding(.horizontal, Space.stackLarge)
        .padding(.vertical, Space.stackSmall)
    }

    private func agentURLPromptRow(_ prompt: AgentURLPrompt) -> some View {
        HStack(spacing: Space.stackMedium) {
            Text("\(prompt.agentName) wants to open \(prompt.displayTarget)")
                .font(Typography.app(TypeStyle.CardSubtitle.size))
                .foregroundStyle(Palette.text)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button("Not now") {
                pendingAgentURLPrompt = nil
            }
            .font(Typography.app(TypeStyle.CardSubtitle.size, .medium))
            .foregroundStyle(Palette.textDim)
            .buttonStyle(.plain)
            .accessibilityIdentifier("live-browser-agent-prompt-dismiss")

            Button("Open") {
                let raw = prompt.rawInput
                pendingAgentURLPrompt = nil
                Task { await navigateToAddress(raw, userInitiated: true) }
            }
            .font(Typography.app(TypeStyle.CardSubtitle.size, .semibold))
            .foregroundStyle(Palette.brand)
            .buttonStyle(.plain)
            .accessibilityIdentifier("live-browser-agent-prompt-open")
        }
        .padding(.horizontal, Space.screenInset)
        .padding(.vertical, Space.stackSmall)
        .background(Palette.surface)
        .accessibilityIdentifier("live-browser-agent-url-prompt")
    }

    private func noticeRow(text: String, actionTitle: String?, action: (() -> Void)?) -> some View {
        HStack(spacing: Space.stackMedium) {
            Text(text)
                .font(Typography.app(TypeStyle.CardSubtitle.size))
                .foregroundStyle(Palette.textDim)
                .lineLimit(2)
            Spacer(minLength: 0)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(Typography.app(TypeStyle.CardSubtitle.size, .semibold))
                    .foregroundStyle(Palette.brand)
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Space.screenInset)
        .padding(.vertical, Space.stackSmall)
        .background(Palette.surface)
    }

    @ViewBuilder
    private func webStage(containerSize: CGSize) -> some View {
        if let stopped = stoppedSite {
            stoppedSiteView(stopped)
        } else if webController.crashed || (webController.loadError != nil && webController.currentURL == nil) {
            VStack(spacing: Space.stackLarge) {
                Text(webController.loadError ?? "This page stopped responding.")
                    .font(Typography.app(TypeStyle.Empty.size))
                    .foregroundStyle(Palette.textDim)
                    .multilineTextAlignment(.center)
                Button("Reload") {
                    webController.reload()
                }
                .font(Typography.app(TypeStyle.PillDetail.size, .semibold))
                .foregroundStyle(Palette.brand)
                .buttonStyle(.plain)
                .accessibilityIdentifier("live-browser-reload-error")
            }
            .padding(Space.screenInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if webController.currentURL == nil && activeSite == nil && !isFixtureMode {
            VStack(spacing: Space.stackMedium) {
                Image(systemName: "globe")
                    .font(.system(size: Size.avatarGlyphPhone, weight: .medium))
                    .foregroundStyle(Palette.textDim)
                Text("Open a local site or web address.")
                    .font(Typography.app(TypeStyle.Empty.size))
                    .foregroundStyle(Palette.textDim)
                Text("Clean profile — separate from Safari.")
                    .font(Typography.app(TypeStyle.CardSubtitle.size))
                    .foregroundStyle(Palette.textFaint)
            }
            .padding(Space.screenInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("live-browser-empty")
        } else {
            LiveBrowserWebView(
                controller: webController,
                pinnedLoopbackPort: activeSite != nil ? bridge?.boundPort : nil,
                onExternalNavigationAttempt: { url in
                    if let safeURL = SiteLoopbackPolicy.validatedExternalRedirectURL(url.absoluteString) {
                        externalRedirectURL = safeURL
                    }
                },
                onFormResubmissionAttempt: { request in
                    pendingFormResubmission = request
                }
            )
            .id(webViewSessionID)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func stoppedSiteView(_ stopped: StoppedSiteState) -> some View {
        VStack(spacing: Space.stackLarge) {
            Image(systemName: "bolt.slash")
                .font(.system(size: Size.avatarGlyphPhone, weight: .medium))
                .foregroundStyle(Palette.textDim)
            VStack(spacing: Space.stackSmall) {
                Text("\(stopped.hostLabel) is not running")
                    .font(Typography.app(TypeStyle.Empty.size, .semibold))
                    .foregroundStyle(Palette.text)
                    .multilineTextAlignment(.center)
                Text("Start the server again or check the address.")
                    .font(Typography.app(TypeStyle.CardSubtitle.size))
                    .foregroundStyle(Palette.textDim)
                    .multilineTextAlignment(.center)
            }
            Button("Try again") {
                Task { await retryStoppedSite(stopped) }
            }
            .font(Typography.app(TypeStyle.PillDetail.size, .semibold))
            .foregroundStyle(Palette.onAccent)
            .padding(.horizontal, Space.screenInset)
            .frame(height: Size.control)
            .background(Palette.brand, in: Capsule())
            .buttonStyle(.plain)
            .accessibilityIdentifier("live-browser-try-again")
        }
        .padding(Space.screenInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live-browser-site-stopped")
    }

    /// Floating bottom capsule bar matching `v2-W.png`: Back, Reload, Open in Safari, Comment toggle.
    private var floatingBar: some View {
        HStack(spacing: Space.stackSmall) {
            Button {
                webController.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: Size.icon - 2, weight: .medium))
                    .foregroundStyle(webController.canGoBack ? Palette.text : Palette.textFaint)
                    .frame(minWidth: Size.control, minHeight: Size.control)
                    .contentShape(Rectangle())
            }
            .disabled(!webController.canGoBack)
            .accessibilityLabel("Back")
            .accessibilityIdentifier("live-browser-back")

            Button {
                if webController.isLoading {
                    webController.stopLoading()
                } else {
                    webController.reload()
                }
            } label: {
                Image(systemName: webController.isLoading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: Size.icon - 2, weight: .medium))
                    .foregroundStyle(Palette.text)
                    .frame(minWidth: Size.control, minHeight: Size.control)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(webController.isLoading ? "Stop" : "Reload")
            .accessibilityIdentifier("live-browser-reload")

            Button {
                if let url = externalSafariURL {
                    openURL(url)
                }
            } label: {
                Image(systemName: "safari")
                    .font(.system(size: Size.icon - 2, weight: .medium))
                    .foregroundStyle(externalSafariURL != nil ? Palette.text : Palette.textFaint)
                    .frame(minWidth: Size.control, minHeight: Size.control)
                    .contentShape(Rectangle())
            }
            .disabled(externalSafariURL == nil)
            .accessibilityLabel("Open in Safari")
            .accessibilityIdentifier("live-browser-safari")

            if !draft.isEmpty {
                Button {
                    showBatchPreview = true
                } label: {
                    Text("\(draft.items.count)")
                        .font(Typography.app(TypeStyle.CountPill.size, .bold))
                        .foregroundStyle(Palette.onAccent)
                        .monospacedDigit()
                        .padding(.horizontal, Space.stackMedium)
                        .frame(minHeight: Size.control - 6)
                        .background(Palette.brand, in: Capsule())
                }
                .accessibilityLabel("Review \(draft.items.count) comments")
                .accessibilityIdentifier("live-browser-review-batch")
            }

            Button {
                commentMode.toggle()
            } label: {
                HStack(spacing: Space.stackSmall) {
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: TypeStyle.PillDetail.size, weight: .semibold))
                    Text("Comment")
                        .font(Typography.app(TypeStyle.PillDetail.size, .semibold))
                }
                .foregroundStyle(commentMode ? Palette.ground : Palette.text)
                .padding(.horizontal, Space.stackLarge)
                .frame(minHeight: Size.control)
                .background(commentMode ? Palette.text : Palette.surface, in: Capsule())
            }
            .accessibilityLabel(commentMode ? "Exit comment mode" : "Comment")
            .accessibilityAddTraits(commentMode ? .isSelected : [])
            .accessibilityIdentifier("live-browser-comment-toggle")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Space.stackMedium)
        .padding(.vertical, Space.stackSmall)
        .background(Palette.surfaceRaised, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Palette.hairline, lineWidth: Size.hairline)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live-browser-floating-bar")
    }

    private var externalSafariURL: URL? {
        if activeSite != nil { return nil }
        guard let url = webController.currentURL else { return nil }
        return SiteLoopbackPolicy.validatedExternalRedirectURL(url.absoluteString)
    }

    private var isFixtureMode: Bool {
        #if DEBUG
        return SidePanelFixture.current == .browser || SidePanelFixture.current == .browserComment
        #else
        return false
        #endif
    }

    // MARK: - Lifecycle & Navigation

    private func initializeBrowser() async {
        // Switching pane/machine/guest session tears down any previous loopback listener and tunnel.
        teardownBridge()
        activeSite = nil
        stoppedSite = nil
        pendingFormResubmission = nil
        sites = []
        externalRedirectURL = nil
        pendingAgentURLPrompt = nil
        handledAgentURLs.removeAll()
        shareURL = nil

        #if DEBUG
        if let fixture = SidePanelFixture.current, (fixture == .browser || fixture == .browserComment) {
            addressText = "localhost:5173"
            webController.onViewportChanged = {
                refreshPendingHighlightRect()
            }
            webController.loadFixtureHTML(SidePanelFixture.browserShopHTML)
            if fixture == .browserComment {
                commentMode = true
                pendingNote = "Make this green and a bit bigger"
                pendingTarget = PendingCommentTarget(
                    kind: .page,
                    highlightRect: CGRect(x: 24, y: 274, width: 132, height: 48),
                    urlPath: "/",
                    viewport: [390, 844],
                    selector: "button.cta-order",
                    role: "button",
                    label: "Order button",
                    textExcerpt: "Order now",
                    page: nil,
                    normalizedRect: nil,
                    snapshotPNG: nil
                )
            }
            return
        }
        #endif

        webController.onNavigationStateChanged = { [weak webController] in
            guard let url = webController?.currentURL else { return }
            if let site = activeSite {
                if let port = bridge?.boundPort,
                   url.host?.lowercased() == "127.0.0.1",
                   url.port == Int(port) {
                    let path = url.path.isEmpty ? "/" : url.path
                    guard !path.hasPrefix("/__herdr_start/") else { return }
                    let suffix = (path == "/" ? "" : path) + (url.query.map { "?\($0)" } ?? "")
                    addressText = site.hostLabel + suffix
                    shareURL = URL(string: "http://\(site.hostLabel)\(path)\(url.query.map { "?\($0)" } ?? "")")
                }
            } else {
                shareURL = url
                addressText = url.absoluteString
            }
        }
        webController.onViewportChanged = {
            refreshPendingHighlightRect()
        }

        if let initialSite = requestedSite {
            requestedSite = nil
            if await client.siteProxyCapable(), let result = try? await client.siteList(target: paneID) {
                sites = result.sites
            }
            let targetSite = sites.first(where: { $0.id == initialSite.id || $0.port == initialSite.port }) ?? initialSite
            await connectToLocalSite(targetSite, path: "/")
        } else if let initial = requestedURL, !initial.isEmpty {
            requestedURL = nil
            // Fetch current site list first so already-discovered sites open immediately,
            // while unlisted ports and public URLs require explicit user confirmation.
            if await client.siteProxyCapable(), let result = try? await client.siteList(target: paneID) {
                sites = result.sites
            }
            await navigateToAddress(initial, userInitiated: false)
        } else {
            await refreshSitesAndAutoConnect()
        }

        await watchSiteListChanges()
    }

    /// The user opened the browser without an address: show the first running site, as the desktop does.
    private func refreshSitesAndAutoConnect() async {
        guard await client.siteProxyCapable() else { return }
        guard let result = try? await client.siteList(target: paneID) else { return }
        sites = result.sites
        if activeSite == nil, webController.currentURL == nil, let first = sites.first {
            await connectToLocalSite(first, path: "/")
        }
    }

    private func watchSiteListChanges() async {
        guard !paneID.isEmpty, await client.siteProxyCapable() else { return }
        let stream = client.subscribeSiteListChanged(paneID: paneID)
        do {
            for try await line in stream {
                if Task.isCancelled { break }
                if case .listChanged = line,
                   let updated = try? await client.siteList(target: paneID) {
                    sites = updated.sites
                    if let current = activeSite {
                        switch SiteListReconciliation.reconcile(activeSite: current, updatedSites: updated.sites) {
                        case .unchanged(let same):
                            activeSite = same
                        case .rebound(let replacement):
                            activeSite = replacement
                            stoppedSite = nil
                            bridge?.updateSiteID(replacement.id, upstreamPort: replacement.port)
                        case .stopped(let port, let hostLabel):
                            markActiveSiteStopped(port: port, hostLabel: hostLabel, wasOwnerPort: current.source == .ownerPort)
                        }
                    }
                }
            }
        } catch {
            // Older servers without `site.list_changed` fall back cleanly to manual refresh.
        }
    }

    private func navigateToAddress(_ input: String, userInitiated: Bool) async {
        addressError = nil
        externalRedirectURL = nil
        if userInitiated {
            pendingAgentURLPrompt = nil
        }

        let normalizedKey = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !userInitiated {
            guard !normalizedKey.isEmpty, !handledAgentURLs.contains(normalizedKey) else { return }
            handledAgentURLs.insert(normalizedKey)
        }

        let displayAgent = (openedByAgent?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "The agent"

        switch SiteAddressParser.parse(input, activeLocalPort: activeSite?.port ?? stoppedSite?.port) {
        case .rejected(let reason):
            if userInitiated {
                addressError = reason
            }

        case .publicURL(let url):
            if !userInitiated {
                // Never auto-open a public URL from an agent request; show a quiet confirmation card once.
                pendingAgentURLPrompt = AgentURLPrompt(
                    agentName: displayAgent,
                    rawInput: normalizedKey,
                    displayTarget: SiteLoopbackPolicy.externalRedirectDisplayLabel(url)
                )
                return
            }
            let wasLocalSite = (activeSite != nil)
            teardownBridge()
            activeSite = nil
            stoppedSite = nil
            if wasLocalSite {
                webController.resetForNewSession()
                webViewSessionID = UUID()
            }
            shareURL = url
            addressText = url.absoluteString
            webController.load(url: url)

        case .localPort(let port, let path):
            let canProxy = await client.siteProxyCapable()
            guard SiteProxyAccess.canUseBrowser(siteProxyCapable: canProxy, paneID: paneID) else {
                addressError = "Update herdr on the machine to open local sites."
                return
            }
            // Keep reusing the active local site (including an owner-typed port) when navigating within it.
            if let current = activeSite, current.port == port, stoppedSite == nil {
                await connectToLocalSite(current, path: path)
                return
            }
            // Prefer an already-discovered site on this port; otherwise owner may authorize via `site.open_port`.
            if let existing = sites.first(where: { $0.port == port }) {
                await connectToLocalSite(existing, path: path)
                return
            }
            guard SiteProxyAccess.canOpenPort(isGuest: isGuest, siteProxyCapable: canProxy, paneID: paneID) else {
                addressError = "No local site is running on port \(port)."
                return
            }
            if !userInitiated {
                // Never auto-call `site.open_port` from an agent request; ask the owner once.
                pendingAgentURLPrompt = AgentURLPrompt(
                    agentName: displayAgent,
                    rawInput: normalizedKey,
                    displayTarget: "localhost:\(port)"
                )
                return
            }
            do {
                let opened = try await client.siteOpenPort(paneID: paneID, port: port)
                if !sites.contains(where: { $0.id == opened.site.id }) {
                    sites.append(opened.site)
                }
                await connectToLocalSite(opened.site, path: path)
            } catch {
                liveBrowserLog.warning("siteOpenPort failed: \(String(describing: error), privacy: .public)")
                addressError = ChatFileLoadError.plainMessage(for: error, fallback: "Could not open this site right now. Try again.")
            }
        }
    }

    private func connectToLocalSite(_ site: SiteInfo, path: String) async {
        // When navigating within the already-connected local site (e.g. typing `/about` or
        // `localhost:3000/about`), load the new path directly on the existing loopback bridge so
        // cookies, storage, and Back history stay intact.
        let safePath = path.hasPrefix("/") ? path : "/" + path
        if activeSite?.id == site.id,
           stoppedSite == nil,
           let port = bridge?.boundPort,
           webController.webView != nil,
           let directURL = URL(string: "http://127.0.0.1:\(port)\(safePath)") {
            addressText = site.hostLabel + (safePath == "/" ? "" : safePath)
            shareURL = URL(string: "http://\(site.hostLabel)\(safePath)")
            webController.load(url: directURL)
            return
        }

        teardownBridge()
        stoppedSite = nil
        // Fresh WKWebView + fresh `.nonPersistent()` data store per local site so cookies on
        // `127.0.0.1` are never shared across two different local sites/ports.
        webController.resetForNewSession()
        webViewSessionID = UUID()
        activeSite = site
        addressText = site.hostLabel + (safePath == "/" ? "" : safePath)
        shareURL = URL(string: "http://\(site.hostLabel)\(safePath)")

        let newBridge = SiteLoopbackBridge(client: client, paneID: paneID, siteID: site.id, upstreamPort: site.port)
        newBridge.onExternalRedirect = { url in
            guard let safeURL = SiteLoopbackPolicy.validatedExternalRedirectURL(url.absoluteString) else { return }
            Task { @MainActor in
                externalRedirectURL = safeURL
            }
        }
        newBridge.onSiteStopped = { _ in
            Task { @MainActor in
                guard activeSite?.id == site.id else { return }
                markActiveSiteStopped(port: site.port, hostLabel: site.hostLabel, wasOwnerPort: site.source == .ownerPort)
            }
        }
        newBridge.onNetworkSwitched = {
            Task { @MainActor in
                reconnectingNotice = true
                await recoverAfterNetworkSwitch()
            }
        }
        do {
            let startURL = try newBridge.start(initialPath: path)
            bridge = newBridge
            webController.load(url: startURL)
        } catch {
            liveBrowserLog.warning("loopback bridge start failed: \(String(describing: error), privacy: .public)")
            addressError = ChatFileLoadError.plainMessage(for: error, fallback: "Could not open this site right now. Try again.")
        }
    }

    private func reloadAfterNetworkSwitch() {
        Task {
            await client.dropReusedSessionForNetworkSwitch()
            await recoverAfterNetworkSwitch()
        }
    }

    private func recoverAfterNetworkSwitch() async {
        defer { reconnectingNotice = false }
        if let current = activeSite {
            if let updated = try? await client.siteList(target: paneID) {
                sites = updated.sites
                if let match = updated.sites.first(where: { $0.port == current.port }) {
                    activeSite = match
                    bridge?.updateSiteID(match.id, upstreamPort: match.port)
                }
            }
        }
        webController.reload()
    }

    private func currentLocalPath(for hostLabel: String) -> String {
        if let url = webController.currentURL,
           let port = bridge?.boundPort,
           url.host?.lowercased() == "127.0.0.1",
           url.port == Int(port) {
            let p = url.path.isEmpty ? "/" : url.path
            if !p.hasPrefix("/__herdr_start/") {
                return p + (url.query.map { "?\($0)" } ?? "")
            }
        }
        if addressText.hasPrefix(hostLabel) {
            let rest = String(addressText.dropFirst(hostLabel.count))
            if rest.hasPrefix("/") { return rest }
        }
        return "/"
    }

    private func markActiveSiteStopped(port: Int, hostLabel: String, wasOwnerPort: Bool) {
        let lastPath = currentLocalPath(for: hostLabel)
        teardownBridge()
        // Keep the site's own address visible and never switch to another site over old content.
        addressText = hostLabel + (lastPath == "/" ? "" : lastPath)
        stoppedSite = StoppedSiteState(
            port: port,
            hostLabel: hostLabel,
            path: lastPath,
            wasOwnerPort: wasOwnerPort
        )
    }

    private func retryStoppedSite(_ stopped: StoppedSiteState) async {
        let canProxy = await client.siteProxyCapable()
        guard SiteProxyAccess.canUseBrowser(siteProxyCapable: canProxy, paneID: paneID) else { return }
        if let result = try? await client.siteList(target: paneID) {
            sites = result.sites
            if let match = result.sites.first(where: { $0.port == stopped.port }) {
                await connectToLocalSite(match, path: stopped.path)
                return
            }
        }
        if stopped.wasOwnerPort,
           SiteProxyAccess.canOpenPort(isGuest: isGuest, siteProxyCapable: canProxy, paneID: paneID),
           let opened = try? await client.siteOpenPort(paneID: paneID, port: stopped.port) {
            if !sites.contains(where: { $0.id == opened.site.id }) {
                sites.append(opened.site)
            }
            await connectToLocalSite(opened.site, path: stopped.path)
            return
        }
        // Still not running: keep its own address and stay on the honest stopped screen.
        addressText = stopped.hostLabel + (stopped.path == "/" ? "" : stopped.path)
        stoppedSite = stopped
    }

    private func teardownBridge() {
        bridge?.stop(closeUpstream: true)
        bridge = nil
    }

    // MARK: - Comment Mode Handling (`SPEC-step3-4` §9.8)

    private func handleOverlaySelection(rect: CGRect, tapPoint: CGPoint, isDrag: Bool, in containerSize: CGSize) {
        let nonce = nonceTracker.issue(at: CommentPickNonce.Point(x: Double(tapPoint.x), y: Double(tapPoint.y)))
        let viewport = webController.viewportSize
        Task {
            let json = await webController.lookupLocator(at: tapPoint, nonce: nonce)

            var payload: CommentPickPayload?
            if let json {
                var tracker = nonceTracker
                if let accepted = CommentPickPayload.accept(rawJSON: json, commentModeActive: commentMode, nonceTracker: &tracker) {
                    nonceTracker = tracker
                    payload = accepted.payload
                }
            } else {
                nonceTracker.clear()
            }

            // Snap highlight to the exact tapped element when not dragging and validated against OUR tap point.
            let resolvedRect: CGRect
            if !isDrag,
               let valid = CommentPickPayload.validatedHighlightRect(
                   elementRect: payload?.elementRect,
                   tapPoint: CommentPickNonce.Point(x: Double(tapPoint.x), y: Double(tapPoint.y)),
                   viewportWidth: Double(containerSize.width),
                   viewportHeight: Double(containerSize.height)
               ) {
                resolvedRect = CGRect(x: valid.x, y: valid.y, width: valid.width, height: valid.height)
            } else {
                resolvedRect = rect
            }

            // Capture native screenshot around the validated element/drag rect with a small margin.
            let cropRect = resolvedRect.insetBy(dx: -12, dy: -12)
            let png = await webController.captureNativeCrop(rect: cropRect)

            pendingNote = ""
            pendingTarget = PendingCommentTarget(
                kind: .page,
                highlightRect: resolvedRect,
                isExplicitDrag: isDrag,
                urlPath: payload?.urlPath ?? webController.currentURL?.path ?? "/",
                viewport: viewport,
                selector: payload?.selector,
                role: payload?.role,
                label: payload?.label,
                textExcerpt: payload?.textExcerpt,
                page: nil,
                normalizedRect: nil,
                snapshotPNG: png
            )
        }
    }

    private func refreshPendingHighlightRect() {
        guard let target = pendingTarget, !target.isExplicitDrag, let selector = target.selector, !selector.isEmpty else {
            return
        }
        let viewport = webController.viewportSize
        let vw = Double(viewport.first ?? 0)
        let vh = Double(viewport.count > 1 ? viewport[1] : 0)
        Task {
            guard let updated = await webController.measureElementRect(selector: selector),
                  let clamped = CommentPickPayload.clampedViewportRect(
                      elementRect: [Double(updated.minX), Double(updated.minY), Double(updated.width), Double(updated.height)],
                      viewportWidth: vw,
                      viewportHeight: vh
                  )
            else { return }
            if var current = pendingTarget, current.selector == selector {
                current.highlightRect = CGRect(
                    x: clamped.x,
                    y: clamped.y,
                    width: clamped.width,
                    height: clamped.height
                )
                pendingTarget = current
            }
        }
    }

    private func commitPendingComment(sendOrReview: Bool) {
        guard let target = pendingTarget else { return }
        let wasEmptyBatch = draft.isEmpty
        let trimmed = pendingNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let nextID = (draft.items.map(\.id).max() ?? 0) + 1
            let attachmentName = "comment-\(nextID).png"
            let rectInts = [
                Int(target.highlightRect.minX.rounded()),
                Int(target.highlightRect.minY.rounded()),
                Int(target.highlightRect.width.rounded()),
                Int(target.highlightRect.height.rounded()),
            ]
            let item = CommentItem(
                id: nextID,
                kind: target.kind,
                note: trimmed,
                urlPath: target.urlPath,
                viewport: target.viewport,
                selector: target.selector,
                role: target.role,
                label: target.label,
                textExcerpt: target.textExcerpt,
                rect: rectInts,
                normalizedRect: target.normalizedRect,
                page: target.page,
                attachmentName: attachmentName
            )
            let attachment = target.snapshotPNG.map { CommentAttachment(name: attachmentName, pngData: $0) }
            draft.append(item: item, attachment: attachment)
        }
        pendingTarget = nil
        pendingNote = ""
        guard sendOrReview, !draft.isEmpty else { return }
        if wasEmptyBatch {
            // Single comment with Send goes out directly without opening the batch review sheet.
            guard let onSendComment else { return }
            let message = draft.formattedMessage()
            let attachments = draft.attachments
            draft.clear()
            commentMode = false
            nonceTracker.clear()
            onSendComment(message, attachments)
        } else {
            showBatchPreview = true
        }
    }
}
