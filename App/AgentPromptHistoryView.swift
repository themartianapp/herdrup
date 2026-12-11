import HerdrKit
import SwiftUI

/// Context-aware per-agent prompt history button shown in an Agent pane's header capsule.
/// Opens `AgentPromptHistorySheet` with the prompts sent to THAT specific agent (newest first),
/// and tapping any prompt jumps straight to it in `ChatView`.
/// (The Agents list keeps using `PromptLogToolbarButton` for the cross-agent prompt log.)
struct AgentPromptHistoryToolbarButton: View {
    @ObservedObject var chatModel: ChatModel
    let client: HerdrClient
    let agentTitle: String
    /// The pane's one prompt-history availability input; no default. Unless it is `.chat` (e.g.
    /// during a recoverable `transcript_unsupported` refusal), cached prompts remain readable,
    /// rows are not selectable, and the pane's selection handler validates it again.
    let availability: AgentPromptHistoryAvailability
    /// True inside a `SectionTopBar` (uses `.sectionBarSlot()`); false inside `PaneHeaderCapsule`
    /// (uses fixed 40 × 44).
    var inSectionBar = false
    var identifier = "pane-prompt-log-button"
    @Binding var isPresented: Bool
    let onSelectPrompt: (String) -> Void

    var body: some View {
        PromptHistoryClockButton(
            isPresented: $isPresented,
            inSectionBar: inSectionBar,
            identifier: identifier,
            accessibilityHintText: "Shows prompts sent to \(agentTitle)"
        ) {
            AgentPromptHistorySheet(
                chatModel: chatModel,
                client: client,
                agentTitle: agentTitle,
                availability: availability,
                onSelect: { turnID in
                    isPresented = false
                    onSelectPrompt(turnID)
                },
                onClose: { isPresented = false }
            )
        }
    }
}

/// Per-agent prompt history list: shows the user prompts from this agent's conversation
/// (newest first) with timestamps and excerpts, plus a button to load earlier pages when
/// `chatModel.hasOlder` is true. Strictly neutral rows using Herdrup design tokens.
struct AgentPromptHistorySheet: View {
    @ObservedObject var chatModel: ChatModel
    let client: HerdrClient
    let agentTitle: String
    let availability: AgentPromptHistoryAvailability
    let onSelect: (String) -> Void
    let onClose: () -> Void

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.displayScale) private var displayScale
    @State private var honoursTurnOrigin = false

    private var items: [AgentPromptHistoryItem] {
        AgentPromptHistoryItem.extract(from: chatModel.turns, honoursOrigin: honoursTurnOrigin)
    }

    private func sheetState(promptCount: Int) -> AgentPromptHistorySheetState {
        AgentPromptHistorySheetState.resolve(
            promptCount: promptCount,
            hasLoadedInitial: chatModel.hasSnapshot,
            isLoadingInitial: chatModel.loadingInitial,
            initialFailure: chatModel.failure,
            availability: availability,
            hasOlder: chatModel.hasOlder
        )
    }

    private var olderState: AgentPromptHistoryOlderState {
        AgentPromptHistoryOlderState.resolve(
            hasOlder: chatModel.hasOlder,
            loadingOlder: chatModel.loadingOlder,
            olderFailed: chatModel.olderFailed,
            failureMessage: chatModel.olderFailureMessage
        )
    }

    var body: some View {
        let prompts = items
        VStack(spacing: 0) {
            header(count: prompts.count)
            Rectangle().fill(Palette.hairlineQuiet).frame(height: 1 / displayScale)
            switch sheetState(promptCount: prompts.count) {
            case .loading:
                loadingState
            case .failed(let message):
                failedState(message: message)
            case .empty(let hasOlder):
                emptyState(hasOlder: hasOlder)
            case .prompts(let canJump, let unavailableMessage, let showsRetry):
                if let unavailableMessage {
                    unavailableBanner(message: unavailableMessage, showsRetry: showsRetry)
                    Rectangle().fill(Palette.hairlineQuiet).frame(height: 1 / displayScale)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(prompts.enumerated()), id: \.element.id) { index, item in
                            if index > 0 {
                                Rectangle()
                                    .fill(Palette.hairlineQuiet)
                                    .frame(height: 1 / displayScale)
                                    .padding(.horizontal, DesignTokens.Space.screenInset)
                            }
                            AgentPromptHistoryRow(
                                item: item,
                                onTap: canJump ? {
                                    AppHaptics.impact(.light)
                                    onSelect(item.turnID)
                                } : nil
                            )
                        }
                        if canJump, olderState != .hidden {
                            loadOlderFooter
                        }
                    }
                    .padding(.bottom, DesignTokens.Space.stackLarge)
                }
                .accessibilityIdentifier("agent-prompt-history-scroll")
            }
        }
        .background(Palette.ground.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-prompt-history-sheet")
        .task {
            async let turnOrigin = client.advertisesTurnOrigin()
            async let refreshTask: Void = chatModel.refresh(client: client)
            honoursTurnOrigin = await turnOrigin
            _ = await refreshTask
        }
    }

    private func header(count: Int) -> some View {
        HStack(spacing: DesignTokens.Space.stackLarge) {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text("Prompts")
                    .font(Typography.app(DesignTokens.Text.BarTitle.size, DesignTokens.Text.BarTitle.weight))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if !agentTitle.isEmpty {
                    Text(count > 0 ? "\(agentTitle) · \(count)" : agentTitle)
                        .font(Typography.app(DesignTokens.Text.PillDetail.size,
                                             DesignTokens.Text.PillDetail.weight))
                        .foregroundStyle(Palette.textFaint)
                        .lineLimit(1)
                        .monospacedDigit()
                }
            }
            Spacer(minLength: DesignTokens.Space.stackMedium)
            if hSizeClass == .compact {
                Button("Done") { onClose() }
                    .buttonStyle(.plain)
                    .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                    .foregroundStyle(Palette.text)
                    .accessibilityIdentifier("agent-prompt-history-done")
            }
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
    }

    private var loadingState: some View {
        VStack(spacing: DesignTokens.Space.stackMedium) {
            Spacer()
            Spinner().foregroundStyle(Palette.textDim)
            Text("Loading prompts…")
                .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                .foregroundStyle(Palette.textDim)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("agent-prompt-history-loading")
    }

    private func unavailableBanner(message: String, showsRetry: Bool) -> some View {
        HStack(spacing: DesignTokens.Space.stackMedium) {
            Text(message)
                .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                .foregroundStyle(Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DesignTokens.Space.stackSmall)
            if showsRetry {
                Button {
                    Task { await chatModel.refresh(client: client) }
                } label: {
                    if chatModel.loadingInitial {
                        Spinner().foregroundStyle(Palette.textDim)
                    } else {
                        Text("Retry")
                            .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                            .foregroundStyle(Palette.brand)
                    }
                }
                .buttonStyle(.plain)
                .disabled(chatModel.loadingInitial)
                .accessibilityIdentifier("agent-prompt-history-retry")
            }
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .background(Palette.surface)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-prompt-history-unavailable-banner")
    }

    private func failedState(message: String) -> some View {
        VStack(spacing: DesignTokens.Space.stackMedium) {
            Spacer()
            Text(message)
                .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                .foregroundStyle(Palette.textDim)
                .multilineTextAlignment(.center)
                .padding(.horizontal, DesignTokens.Space.screenInset)
            Button {
                Task { await chatModel.refresh(client: client) }
            } label: {
                Text("Retry")
                    .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                    .foregroundStyle(Palette.brand)
                    .padding(.horizontal, DesignTokens.Space.screenInset)
                    .padding(.vertical, DesignTokens.Space.stackSmall)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agent-prompt-history-retry")
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("agent-prompt-history-error")
    }

    private func emptyState(hasOlder: Bool) -> some View {
        VStack(spacing: DesignTokens.Space.stackSmall) {
            Spacer()
            Text("No prompts yet")
                .font(Typography.app(DesignTokens.Text.Placeholder.size, DesignTokens.Text.Placeholder.weight))
                .foregroundStyle(Palette.textDim)
            if hasOlder {
                loadOlderControl
                    .padding(.top, DesignTokens.Space.stackSmall)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("agent-prompt-history-empty")
    }

    private var loadOlderFooter: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Palette.hairlineQuiet)
                .frame(height: 1 / displayScale)
                .padding(.horizontal, DesignTokens.Space.screenInset)
            loadOlderControl
                .frame(maxWidth: .infinity)
                .padding(.vertical, DesignTokens.Space.stackLarge)
        }
    }

    @ViewBuilder
    private var loadOlderControl: some View {
        switch olderState {
        case .hidden:
            EmptyView()
        case .ready, .loading:
            Button {
                Task { _ = await chatModel.loadOlder(client: client) }
            } label: {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    if chatModel.loadingOlder {
                        Spinner().foregroundStyle(Palette.textDim)
                    }
                    Text(chatModel.loadingOlder ? "Loading earlier prompts…" : "Load earlier prompts")
                        .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                        .foregroundStyle(chatModel.loadingOlder ? Palette.textDim : Palette.brand)
                }
                .padding(.horizontal, DesignTokens.Space.screenInset)
                .padding(.vertical, DesignTokens.Space.stackSmall)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(chatModel.loadingOlder)
            .accessibilityIdentifier("agent-prompt-history-load-older")
        case .failed(let message):
            VStack(spacing: DesignTokens.Space.stackTight) {
                Text(message)
                    .font(Typography.app(DesignTokens.Text.PillDetail.size,
                                         DesignTokens.Text.PillDetail.weight))
                    .foregroundStyle(Palette.textDim)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, DesignTokens.Space.screenInset)
                Button {
                    Task { _ = await chatModel.loadOlder(client: client) }
                } label: {
                    Text("Retry")
                        .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                        .foregroundStyle(Palette.brand)
                        .padding(.horizontal, DesignTokens.Space.screenInset)
                        .padding(.vertical, DesignTokens.Space.stackTight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("agent-prompt-history-load-older-retry")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("agent-prompt-history-load-older-error")
        }
    }
}

private struct AgentPromptHistoryRow: View {
    let item: AgentPromptHistoryItem
    /// Non-nil when Chat is available and tapping jumps to the prompt; nil keeps the cached row
    /// readable without dismissing or jumping while Chat is unavailable.
    let onTap: (() -> Void)?

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State private var hovered = false

    /// The prompt reads as an agent row does (`text.rowName` / `text.rowPreview`, system
    /// font), the phone roles in a compact width, as the agent list picks them.
    private var regular: Bool { hSizeClass == .regular }
    private var excerptFont: Font {
        .system(size: (regular ? DesignTokens.Text.RowName.size : DesignTokens.Text.RowNamePhone.size)
                    * Typography.scale,
                weight: regular ? DesignTokens.Text.RowName.weight : DesignTokens.Text.RowNamePhone.weight)
    }
    private var subtitleFont: Font {
        .system(size: (regular ? DesignTokens.Text.RowPreview.size : DesignTokens.Text.RowPreviewPhone.size)
                    * Typography.scale,
                weight: regular ? DesignTokens.Text.RowPreview.weight : DesignTokens.Text.RowPreviewPhone.weight)
    }

    private var subtitleLine: String? {
        var parts: [String] = []
        if case .guest(let name) = item.author {
            let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            parts.append(trimmed.isEmpty ? "Guest" : trimmed)
        }
        if let reply = item.replyPreview, !reply.isEmpty {
            parts.append(reply)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var ageText: String {
        let nowMs = UInt64(max(Date().timeIntervalSince1970 * 1000, 0))
        return AgentPromptHistoryItem.shortAge(fromUnixMs: item.startMs, nowMs: nowMs)
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
                // The excerpt takes every point the age leaves: beside a Spacer it was offered
                // only part of the row and wrapped mid-line.
                Text(item.excerpt)
                    .font(excerptFont)
                    .foregroundStyle(Palette.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !ageText.isEmpty {
                    Text(ageText)
                        .font(Typography.machine(DesignTokens.Text.CardSubtitle.size,
                                                 DesignTokens.Text.CardSubtitle.weight))
                        .foregroundStyle(Palette.textFaint)
                        .monospacedDigit()
                        .fixedSize()
                }
            }
            if let subtitleLine {
                Text(subtitleLine)
                    .font(subtitleFont)
                    .foregroundStyle(Palette.textDim)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .background(onTap != nil && hovered ? Palette.surface : Palette.ground)
        .contentShape(Rectangle())
    }

    var body: some View {
        if let onTap {
            Button(action: onTap) {
                rowContent
            }
            .buttonStyle(.listRow)
            .onHover { hovered = $0 }
            .accessibilityElement(children: .combine)
            .accessibilityHint("Jumps to this prompt in chat")
            .accessibilityIdentifier("agent-prompt-history-row-\(item.turnID)")
        } else {
            rowContent
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("agent-prompt-history-row-\(item.turnID)")
        }
    }
}
