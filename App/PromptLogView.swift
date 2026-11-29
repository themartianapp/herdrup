import HerdrKit
import SwiftUI
import UIKit

/// User preference for showing guest-sent prompts in prompt history (default off).
enum PromptLogPreference {
    static let includeGuestsKey = "promptLog.includeGuests"

    static var includeGuests: Bool {
        UserDefaults.standard.bool(forKey: includeGuestsKey)
    }
}

/// Session-scoped prompt history store: fans out `prompt_log.list` across the connected machine
/// and its federated peers (same pattern as `GuestAccessModel`), keeps stale per-machine data
/// on failure, skips machines without the `prompt_log` capability, refreshes on `prompt_log.changed`
/// and ambient polls, and applies optimistic mark-read updates.
@MainActor
final class PromptLogStore: ObservableObject {
    @Published private(set) var board = PromptLogBoard.empty
    @Published private(set) var supported = false
    @Published private(set) var loaded = false
    @Published private(set) var badgeCount = 0

    /// Cached per-machine batches keyed by `machine.alias ?? ""`.
    private var batchesByMachine: [String: PromptLogMachineBatch] = [:]
    private var lastMachines: [GuestMachine] = []
    private var lastIncludeGuests = false
    /// Generation counter so a slower earlier load cannot overwrite a newer one.
    private var generation = 0

    private struct MachineResult: Sendable {
        let machine: GuestMachine
        let entries: [PromptLogEntry]?
        let error: Error?
    }

    func refresh(client: HerdrClient, machines: [GuestMachine], includeGuests: Bool) async {
        lastMachines = machines
        lastIncludeGuests = includeGuests
        let caps = try? await client.knownCapabilities()
        guard caps?.promptLog == true else {
            supported = false
            loaded = true
            batchesByMachine = [:]
            board = .empty
            badgeCount = 0
            return
        }
        supported = true

        generation += 1
        let mine = generation
        let targets = machines.isEmpty ? [GuestMachine(alias: nil, label: "")] : machines

        let results = await withTaskGroup(of: (Int, MachineResult).self) { group in
            for (index, machine) in targets.enumerated() {
                group.addTask {
                    do {
                        let list = try await client.promptLog(
                            machine: machine.alias,
                            includeGuests: includeGuests,
                            limit: 200
                        )
                        return (index, MachineResult(machine: machine, entries: list.entries, error: nil))
                    } catch {
                        return (index, MachineResult(machine: machine, entries: nil, error: error))
                    }
                }
            }
            var out: [(Int, MachineResult)] = []
            for await result in group { out.append(result) }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
        guard mine == generation else { return }

        let activeKeys = Set(targets.map { $0.alias ?? "" })
        batchesByMachine = batchesByMachine.filter { activeKeys.contains($0.key) }

        for result in results {
            let key = result.machine.alias ?? ""
            if let error = result.error {
                if Self.isMissingFeature(error) {
                    // Peer daemon predates prompt_log: skip it cleanly.
                    batchesByMachine.removeValue(forKey: key)
                }
                // Transient error: keep any stale batch for this machine.
                continue
            }
            if let entries = result.entries {
                batchesByMachine[key] = PromptLogMachineBatch(
                    machineAlias: result.machine.alias,
                    machineLabel: result.machine.label,
                    entries: entries
                )
            }
        }
        loaded = true
        rebuildBoard()
    }

    /// Re-filters locally right away (so turning off hides guests immediately) and refetches
    /// from the servers (so turning on brings guest entries in).
    func setIncludeGuests(_ includeGuests: Bool, client: HerdrClient, machines: [GuestMachine]) async {
        lastIncludeGuests = includeGuests
        rebuildBoard()
        await refresh(client: client, machines: machines, includeGuests: includeGuests)
    }

    /// Optimistically marks one entry read, then sends `prompt_log.mark_read` to its machine.
    func markRead(_ item: PromptLogItem, client: HerdrClient) {
        guard item.entry.canMarkRead else { return }
        let key = item.machineAlias ?? ""
        if let batch = batchesByMachine[key] {
            var updated = batch.entries
            if let idx = updated.firstIndex(where: { $0.id == item.entry.id }) {
                updated[idx].read = true
                batchesByMachine[key] = PromptLogMachineBatch(
                    machineAlias: batch.machineAlias,
                    machineLabel: batch.machineLabel,
                    entries: updated
                )
                rebuildBoard()
            }
        }
        let alias = item.machineAlias
        let entryID = item.entry.id
        Task {
            _ = try? await client.promptLogMarkRead(machine: alias, ids: [entryID])
        }
    }

    /// Optimistically marks every unread finished entry read across all machines, then tells
    /// each machine that had unread entries. With guest prompts included that is
    /// `prompt_log.mark_read { all: true }`; with them hidden it names the shown entries, so
    /// guest prompts the owner cannot see stay unread.
    func markAllRead(client: HerdrClient) {
        var toMark: [(alias: String?, ids: [String])] = []
        for (key, batch) in batchesByMachine {
            var ids: [String] = []
            var updated = batch.entries
            for idx in updated.indices where updated[idx].canMarkRead {
                updated[idx].read = true
                ids.append(updated[idx].id)
            }
            if !ids.isEmpty {
                batchesByMachine[key] = PromptLogMachineBatch(
                    machineAlias: batch.machineAlias,
                    machineLabel: batch.machineLabel,
                    entries: updated
                )
                toMark.append((batch.machineAlias, ids))
            }
        }
        guard !toMark.isEmpty else { return }
        rebuildBoard()
        let includeGuests = lastIncludeGuests
        Task {
            await withTaskGroup(of: Void.self) { group in
                for target in toMark {
                    group.addTask {
                        if includeGuests {
                            _ = try? await client.promptLogMarkRead(machine: target.alias, all: true)
                        } else {
                            _ = try? await client.promptLogMarkRead(machine: target.alias, ids: target.ids)
                        }
                    }
                }
            }
        }
    }

    /// Runs the `prompt_log.changed` subscription alongside a 30 s ambient backstop poll until
    /// cancelled. Uses the latest machines and guest-inclusion preference passed to `refresh`.
    func runLiveLoop(client: HerdrClient) async {
        guard supported else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.runEventStream(client: client) }
            group.addTask { await self.runAmbientPoll(client: client) }
        }
    }

    private func runAmbientPoll(client: HerdrClient) async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            if Task.isCancelled { return }
            await refresh(client: client, machines: lastMachines, includeGuests: lastIncludeGuests)
        }
    }

    /// Watches `prompt_log.changed` and refreshes whenever the server's revision advances.
    private func runEventStream(client: HerdrClient) async {
        var backoffSeconds: UInt64 = 2
        while !Task.isCancelled {
            do {
                for try await line in client.subscribePromptLogChanges() {
                    if Task.isCancelled { return }
                    switch line {
                    case .started:
                        backoffSeconds = 2
                    case .changed:
                        await refresh(client: client, machines: lastMachines, includeGuests: lastIncludeGuests)
                    case .other:
                        break
                    }
                }
            } catch {
                if Self.isMissingFeature(error) { return }
            }
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: backoffSeconds * 1_000_000_000)
            backoffSeconds = min(backoffSeconds * 2, 30)
        }
    }

    private func rebuildBoard() {
        let built = PromptLogBoard.build(
            from: Array(batchesByMachine.values),
            includeGuests: lastIncludeGuests
        )
        board = built
        badgeCount = built.badgeCount
    }

    private static func isMissingFeature(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        return api.code == "unsupported" || api.isUnknownMethod
    }
}

// MARK: - Top bar / header capsule button

/// Clock button with red open+unread count badge. Observes `PromptLogStore` itself so badge
/// updates redraw only this button, not the surrounding section or tab host.
/// Presents `PromptLogSheet` as a bottom sheet on iPhone and a popover on iPad/Mac.
struct PromptLogToolbarButton: View {
    @ObservedObject var store: PromptLogStore
    let client: HerdrClient
    let agents: [AgentInfo]
    let onOpen: (PromptLogItem) -> Void
    /// True inside a `SectionTopBar` (uses `.sectionBarSlot()`); false inside `PaneHeaderCapsule`
    /// or `GramView.headerTrailing` (uses fixed 40 × 44).
    var inSectionBar = true
    var identifier = "prompt-log-button"

    @State private var showing = false

    var body: some View {
        if store.supported {
            Button { showing = true } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "clock")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Palette.text)
                    if store.badgeCount > 0 {
                        badge(store.badgeCount)
                            .offset(x: 9, y: -8)
                    }
                }
                .modifier(SlotModifier(inSectionBar: inSectionBar))
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel("Prompt history")
            .accessibilityValue(store.badgeCount > 0 ? "\(store.badgeCount)" : "")
            .accessibilityIdentifier(identifier)
            .popover(isPresented: $showing, arrowEdge: .top) {
                PromptLogSheet(
                    store: store,
                    client: client,
                    agents: agents,
                    onOpen: { item in
                        showing = false
                        onOpen(item)
                    },
                    onClose: { showing = false }
                )
                .frame(idealWidth: 380, idealHeight: 520)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.medium, .large])
            }
        }
    }

    /// Matches `TerminalHomeView.tabBadge`: red capsule with white monospaced digits.
    private func badge(_ count: Int) -> some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.system(size: DesignTokens.Text.BadgeCount.size,
                          weight: DesignTokens.Text.BadgeCount.weight))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .frame(minWidth: 16, minHeight: 16)
            .background(Capsule().fill(Color(uiColor: .systemRed)))
            .accessibilityHidden(true)
    }

    private struct SlotModifier: ViewModifier {
        let inSectionBar: Bool
        @ViewBuilder
        func body(content: Content) -> some View {
            if inSectionBar {
                content.sectionBarSlot()
            } else {
                content.frame(width: 40, height: 44).contentShape(Rectangle())
            }
        }
    }
}

// MARK: - D3 "Sections" sheet / popover

struct PromptLogSheet: View {
    @ObservedObject var store: PromptLogStore
    let client: HerdrClient
    let agents: [AgentInfo]
    let onOpen: (PromptLogItem) -> Void
    let onClose: () -> Void

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.displayScale) private var displayScale
    @State private var showEarlier = false
    @State private var rowSwipes = RowSwipeController(edge: .trailing)

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Palette.hairlineQuiet).frame(height: 1 / displayScale)
            if store.board.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !store.board.needsYou.isEmpty {
                            sectionBlock(title: "Needs you", items: store.board.needsYou,
                                         id: "prompt-log-section-needs-you")
                        }
                        if !store.board.working.isEmpty {
                            sectionBlock(title: "Working", items: store.board.working,
                                         id: "prompt-log-section-working")
                        }
                        if !store.board.newReplies.isEmpty {
                            sectionBlock(title: "New replies", items: store.board.newReplies,
                                         id: "prompt-log-section-new-replies")
                        }
                        if !store.board.earlier.isEmpty {
                            earlierDisclosure
                            if showEarlier {
                                ForEach(store.board.earlier) { item in
                                    row(for: item)
                                }
                            }
                        }
                    }
                    .padding(.bottom, 12)
                    .background {
                        ScrollActivityObserver(
                            isEnabled: true,
                            onChange: { _ in },
                            onSample: { rowSwipes.attach($0) }
                        )
                    }
                }
                .accessibilityIdentifier("prompt-log-scroll")
            }
        }
        .background(Palette.ground.ignoresSafeArea())
        .accessibilityIdentifier("prompt-log-sheet")
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Waiting on agents")
                .font(Typography.app(17, .semibold))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if store.board.hasUnreadReplies {
                Button("Mark all read") {
                    store.markAllRead(client: client)
                }
                .buttonStyle(.plain)
                .font(Typography.app(13, .medium))
                .foregroundStyle(Palette.textDim)
                .accessibilityIdentifier("prompt-log-mark-all-read")
            }
            if hSizeClass == .compact {
                Button("Done") { onClose() }
                    .buttonStyle(.plain)
                    .font(Typography.app(15, .semibold))
                    .foregroundStyle(Palette.text)
                    .accessibilityIdentifier("prompt-log-done")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Spacer()
            Text("No recent prompts")
                .font(Typography.app(15, .medium))
                .foregroundStyle(Palette.textDim)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sectionBlock(title: String, items: [PromptLogItem], id: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title)
                    .font(Typography.app(12, .medium))
                    .foregroundStyle(Palette.textFaint)
                Spacer()
                Text("\(items.count)")
                    .font(Typography.machine(12, .regular))
                    .foregroundStyle(Palette.textFaint)
                    .monospacedDigit()
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(title), \(items.count)")
            .accessibilityIdentifier(id)

            ForEach(items) { item in
                row(for: item)
            }
        }
    }

    private var earlierDisclosure: some View {
        let count = store.board.earlier.count
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) { showEarlier.toggle() }
        } label: {
            HStack(spacing: DesignTokens.Space.stackMedium) {
                Text("Earlier")
                    .font(Typography.app(DesignTokens.Text.DisclosureTitle.size,
                                         DesignTokens.Text.DisclosureTitle.weight))
                    .foregroundStyle(Palette.text)
                Spacer(minLength: DesignTokens.Space.stackMedium)
                Text("\(count)")
                    .font(Typography.app(DesignTokens.Text.DisclosureCount.size,
                                         DesignTokens.Text.DisclosureCount.weight))
                    .foregroundStyle(Palette.textDim)
                    .monospacedDigit()
                Image(systemName: showEarlier ? "chevron.down" : "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.textFaint)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: DesignTokens.Size.disclosureRow)
            .overlay(alignment: .top) {
                Rectangle().fill(Palette.hairlineQuiet).frame(height: 1 / displayScale)
                    .padding(.horizontal, 16)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Earlier, \(count)")
        .accessibilityValue(showEarlier ? "expanded" : "collapsed")
        .accessibilityIdentifier("prompt-log-earlier")
    }

    private func row(for item: PromptLogItem) -> some View {
        let matched = matchedAgent(for: item)
        return PromptLogRow(
            item: item,
            agent: matched,
            swipes: rowSwipes,
            onMarkRead: { store.markRead(item, client: client) },
            onOpen: { onOpen(item) }
        )
    }

    private func matchedAgent(for item: PromptLogItem) -> AgentInfo? {
        let qualified = item.qualifiedPaneID
        if let byPane = agents.first(where: { $0.paneID == qualified }) {
            return byPane
        }
        if !item.entry.terminalID.isEmpty,
           let byTerminal = agents.first(where: {
               $0.terminalID == item.entry.terminalID && $0.machineID == item.machineAlias
           }) {
            return byTerminal
        }
        return nil
    }
}

private struct PromptLogRow: View {
    let item: PromptLogItem
    let agent: AgentInfo?
    let swipes: RowSwipeController
    let onMarkRead: () -> Void
    let onOpen: () -> Void

    @State private var hovered = false

    private var entry: PromptLogEntry { item.entry }

    private var agentDisplayName: String {
        agent?.displayName ?? entry.displayAgentName
    }

    private var subtitleLine: String {
        var prefix = agentDisplayName
        if entry.author == .guest, let guestName = entry.guest?.name, !guestName.isEmpty {
            prefix = "\(prefix) · \(guestName)"
        }
        if let reply = entry.reply?.trimmingCharacters(in: .whitespacesAndNewlines), !reply.isEmpty {
            let singleLine = reply.replacingOccurrences(of: "\n", with: " ")
            return "\(prefix): \(singleLine)"
        }
        switch entry.state {
        case .queued:
            return "\(prefix) · Queued"
        case .working:
            return entry.isUntitledTerminalPrompt ? "\(prefix) · Typed in terminal" : "\(prefix) · Working"
        case .replied:
            return "\(prefix) · Replied"
        case .stopped:
            return "\(prefix) · Stopped"
        case .gone:
            return "\(prefix) · Gone"
        }
    }

    private var ageText: String {
        Self.shortAge(fromUnixMs: entry.repliedUnixMs ?? entry.createdUnixMs)
    }

    private var swipeActions: [RowSwipeAction] {
        var actions: [RowSwipeAction] = []
        if entry.canMarkRead {
            actions.append(RowSwipeAction(
                title: "Mark read",
                systemImage: "checkmark",
                tint: Palette.surfaceRaised,
                ink: Palette.text,
                identifier: "prompt-log-swipe-mark-read-\(entry.id)",
                action: onMarkRead
            ))
        }
        actions.append(RowSwipeAction(
            title: "Open",
            systemImage: "arrow.up.right",
            tint: Palette.text,
            ink: Palette.ground,
            identifier: "prompt-log-swipe-open-\(entry.id)",
            action: onOpen
        ))
        return actions
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .center, spacing: 10) {
                AgentAvatarView(
                    agent: agent,
                    name: agentDisplayName,
                    size: 32,
                    glyphSize: 14
                )
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(entry.displayPrompt)
                            .font(Typography.app(14, .medium))
                            .foregroundStyle(entry.isUntitledTerminalPrompt ? Palette.textDim : Palette.text)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(ageText)
                            .font(Typography.app(12))
                            .foregroundStyle(Palette.textFaint)
                            .monospacedDigit()
                            .opacity(hovered ? 0 : 1)
                    }
                    Text(subtitleLine)
                        .font(Typography.app(13))
                        .foregroundStyle(Palette.textDim)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(hovered ? Palette.surface : Palette.ground)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            if hovered {
                hoverActions
                    .padding(.trailing, 12)
            }
        }
        .onHover { hovered = $0 }
        .trailingSwipeActions(swipeActions, id: item.id, in: swipes)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("prompt-log-row-\(entry.id)")
    }

    private var hoverActions: some View {
        HStack(spacing: 6) {
            if entry.canMarkRead {
                Button { onMarkRead() } label: {
                    Label("Mark read", systemImage: "checkmark")
                        .font(Typography.app(12, .semibold))
                        .foregroundStyle(Palette.text)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Capsule().fill(Palette.surfaceRaised))
                        .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("prompt-log-hover-mark-read-\(entry.id)")
            }
            Button { onOpen() } label: {
                Label("Open", systemImage: "arrow.up.right")
                    .font(Typography.app(12, .semibold))
                    .foregroundStyle(Palette.ground)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(Capsule().fill(Palette.text))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("prompt-log-hover-open-\(entry.id)")
        }
        .padding(.leading, 18)
        .background(
            LinearGradient(
                colors: [Palette.surface.opacity(0), Palette.surface, Palette.surface],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
    }

    private static func shortAge(fromUnixMs unixMs: UInt64, now: Date = Date()) -> String {
        guard unixMs > 0 else { return "" }
        let elapsed = max(0, Int(now.timeIntervalSince1970 - Double(unixMs) / 1000.0))
        if elapsed < 60 { return "now" }
        let minutes = elapsed / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        return "\(days)d"
    }
}
