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
    @Published private(set) var badgeCount = 0
    @Published private(set) var popoverState = PromptLogPopoverState()
    /// The capability ping failed, so whether this server has `prompt_log` is not known yet
    /// (not the same as a server that answered without it). `runLiveLoop` asks again.
    private(set) var supportUnknown = false

    func isPopoverPresented(for sourceID: String) -> Bool {
        popoverState.isPresented(for: sourceID)
    }

    func setPopoverPresented(_ presented: Bool, for sourceID: String) {
        var next = popoverState
        next.setPresented(presented, for: sourceID)
        if next != popoverState { popoverState = next }
    }

    func dismissPopover() {
        var next = popoverState
        next.dismiss()
        if next != popoverState { popoverState = next }
    }

    /// Supported, or not known yet: worth reading again.
    var maySupport: Bool { supported || supportUnknown }

    /// Last read per-machine batches keyed by `machine.alias ?? ""`.
    private var batchesByMachine: [String: PromptLogMachineBatch] = [:]
    /// Which machines answered their last read.
    @Published private var reads = PromptLogReads()
    /// The connected herdr's saved machines, from its last answered `machine.status`.
    private(set) var savedMachines: [SavedMachineStatus] = []
    /// Marks shown read over the batches: while being sent (a refused one goes at once, so its
    /// replies show unread again even when no read follows) and, once taken, until a successful
    /// read of their machine started after the ack (see `PromptLogPendingMark.settle`).
    private var pendingMarks: [PromptLogPendingMark] = []
    private var markSends = 0
    /// One sequence for read starts and mark acks, so a read started before an ack cannot
    /// confirm it.
    private var sequence = 0
    private var lastMachines: [GuestMachine] = []
    /// The machines read: the connected herdr alone until the home names them.
    private var readMachines: [GuestMachine] {
        lastMachines.isEmpty ? [GuestMachine(alias: nil, label: "")] : lastMachines
    }
    private var lastIncludeGuests = false
    /// Monotonic counter bumped on each refresh; `appliedGeneration` tracks the newest applied
    /// response per machine so a cancelled or failed newer refresh (e.g. quickly closing the
    /// sheet) never discards an older in-flight refresh that succeeded (#1452), while a stale
    /// older response still cannot overwrite a newer applied one.
    private var generation = 0
    private var appliedGeneration: [String: Int] = [:]
    /// Bumped when `includeGuests` changes so an in-flight read for the old filter is dropped.
    private var filterGeneration = 0
    /// Skips federated peers known to lack `prompt_log` until re-probe, reachability change, or open.
    private var peerFilter = PromptLogPeerFilter()
    private var lastPeerSummaries: [PeerSummary] = []
    /// The chat the owner sees, if any (`chatShown`), and which of its replies went read.
    private var seen: SeenChat?
    /// The home's roster, for finding each prompt's agent (`updateRoster`). Not published:
    /// nothing draws from it.
    private var roster: [AgentInfo] = []
    private var autoRead = PromptLogAutoRead()
    /// A read of the shown chat is queued for the end of this main-queue turn (`queueSeenRead`).
    private var seenReadQueued = false
    /// The read due when the shown chat's youngest pending reply row has held for the dwell
    /// (`PromptLogSeenChat.pendingUntil`), replaced on every read.
    private var seenReadDue: DispatchWorkItem?

    /// A shown chat (`chatShown`): its pane (`AgentInfo.paneID`), its conversation, the board
    /// that finds each prompt's agent, the client its marks go through, and when (`SeenClock`)
    /// it began to show: no reply's dwell starts earlier.
    private struct SeenChat {
        let paneID: String
        let model: ChatModel
        let agents: [AgentInfo]
        let client: HerdrClient
        let since: Double
    }

    /// Names the machines whose prompts could not be read; nil when all could.
    var failureNote: String? { reads.failureNote(for: readMachines) }
    /// What the sheet says when `board` is empty.
    var emptyText: String { reads.emptyText(for: readMachines) }

    private struct MachineResult: Sendable {
        let machine: GuestMachine
        let list: PromptLogListResult?
        let error: Error?
    }

    /// Reads the saved machines (`machine.status`). A failed read keeps the last ones, shows as
    /// a failure (a saved machine may be missing) and is tried again by `poll`.
    func readSavedMachines(client: HerdrClient) async {
        do {
            savedMachines = try await client.machineStatuses()
            reads.recordSavedMachines(answered: true)
        } catch {
            // A herdr that predates `machine.status` has none to name.
            if Self.isMissingFeature(error) {
                reads.recordSavedMachines(answered: true)
            } else if !Task.isCancelled {
                reads.recordSavedMachines(answered: false)
            }
        }
    }

    func refresh(
        client: HerdrClient,
        machines: [GuestMachine],
        includeGuests: Bool,
        onlyAliases: Set<String>? = nil,
        includeUnsupported: Bool = false
    ) async {
        if includeGuests != lastIncludeGuests {
            filterGeneration += 1
        }
        lastMachines = machines
        lastIncludeGuests = includeGuests
        let caps: ServerCapabilities?
        do {
            caps = try await client.knownCapabilities()
        } catch {
            // No answer is not a "no": keep what is shown and let the backstop ask again.
            supportUnknown = !supported
            return
        }
        supportUnknown = false
        guard caps?.promptLog == true else {
            supported = false
            batchesByMachine = [:]
            reads.reset()
            peerFilter.reset()
            lastPeerSummaries = []
            appliedGeneration = [:]
            board = .empty
            badgeCount = 0
            return
        }
        supported = true

        let allTargets = readMachines
        let activePeerAliases = Set(allTargets.compactMap(\.alias).filter { !$0.isEmpty })
        peerFilter.prune(keepingAliases: activePeerAliases)
        reads.prune(keepingAliases: activePeerAliases)
        let now = Date().timeIntervalSinceReferenceDate
        let targets = allTargets.filter {
            peerFilter.shouldQuery(alias: $0.alias, now: now, onlyAliases: onlyAliases, includeUnsupported: includeUnsupported)
        }
        guard !targets.isEmpty else {
            let activeKeys = Set(allTargets.map { $0.alias ?? "" })
            batchesByMachine = batchesByMachine.filter { activeKeys.contains($0.key) }
            rebuildBoard()
            return
        }

        generation += 1
        let mine = generation
        let myFilter = filterGeneration
        sequence += 1
        let started = sequence

        let results = await withTaskGroup(of: (Int, MachineResult).self) { group in
            for (index, machine) in targets.enumerated() {
                group.addTask {
                    do {
                        let alias = machine.alias
                        let list = try await PromptLogListResult.paged { beforeID in
                            try await client.promptLog(
                                machine: alias,
                                includeGuests: includeGuests,
                                limit: 200,
                                beforeID: beforeID
                            )
                        }
                        return (index, MachineResult(machine: machine, list: list, error: nil))
                    } catch {
                        return (index, MachineResult(machine: machine, list: nil, error: error))
                    }
                }
            }
            var out: [(Int, MachineResult)] = []
            for await result in group { out.append(result) }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
        guard myFilter == filterGeneration else { return }

        let activeKeys = Set(readMachines.map { $0.alias ?? "" })
        batchesByMachine = batchesByMachine.filter { activeKeys.contains($0.key) }

        let finishedAt = Date().timeIntervalSinceReferenceDate
        var fresh = Set<String>()
        for result in results {
            let key = result.machine.alias ?? ""
            guard activeKeys.contains(key), mine > (appliedGeneration[key] ?? 0) else { continue }
            if let error = result.error {
                if Self.isMissingFeature(error) {
                    // Peer daemon predates prompt_log: remember and skip it cleanly unless a
                    // newer reachability change cleared this peer while the pass was in flight.
                    peerFilter.recordUnsupported(alias: result.machine.alias, at: finishedAt, startedSeq: started)
                    batchesByMachine.removeValue(forKey: key)
                    reads.record(alias: result.machine.alias, answered: true)
                } else if !Task.isCancelled {
                    peerFilter.recordFailed(alias: result.machine.alias)
                    reads.record(alias: result.machine.alias, answered: false)
                }
                // Transient error or cancellation: keep any stale batch and leave
                // `appliedGeneration[key]` untouched so an older in-flight read can still land.
                continue
            }
            if let list = result.list {
                appliedGeneration[key] = mine
                peerFilter.recordSupported(alias: result.machine.alias)
                reads.record(alias: result.machine.alias, answered: true)
                fresh.insert(key)
                batchesByMachine[key] = PromptLogMachineBatch(
                    machineAlias: result.machine.alias,
                    machineLabel: result.machine.label,
                    entries: list.entries,
                    open: list.open,
                    unread: list.unread,
                    countedGuests: includeGuests,
                    hasOlder: list.nextBeforeID != nil
                )
            }
        }
        pendingMarks = PromptLogPendingMark.settle(pendingMarks, loaded: Set(batchesByMachine.keys),
                                                   fresh: fresh, started: started)
        rebuildBoard()
        readSeenReplies()
    }

    /// Called when the sheet/popover opens so unsupported peers are re-probed on demand.
    func refreshOnOpen(client: HerdrClient) async {
        guard maySupport else { return }
        await refresh(client: client, machines: lastMachines,
                      includeGuests: lastIncludeGuests, includeUnsupported: true)
    }

    /// Updates tracked `PeerSummary` reachability; any peer whose reachability changed (e.g.
    /// restarted/upgraded and reconnected) is cleared from the unsupported cache and re-probed.
    func peersChanged(
        _ next: [PeerSummary],
        client: HerdrClient,
        machines: [GuestMachine],
        includeGuests: Bool
    ) async {
        sequence += 1
        let cleared = peerFilter.clearReconnected(previous: lastPeerSummaries, next: next, seq: sequence)
        lastPeerSummaries = next
        if machines != lastMachines {
            await refresh(client: client, machines: machines, includeGuests: includeGuests)
        } else if !cleared.isEmpty {
            await refresh(client: client, machines: machines, includeGuests: includeGuests,
                          onlyAliases: Set(cleared))
        }
    }

    /// Re-filters locally right away (so turning off hides guests immediately) and refetches
    /// from the servers (herdr's totals are for the filter they were read with, and turning on
    /// brings guest entries in).
    func setIncludeGuests(_ includeGuests: Bool, client: HerdrClient, machines: [GuestMachine]) async {
        lastIncludeGuests = includeGuests
        rebuildBoard()
        await refresh(client: client, machines: machines, includeGuests: includeGuests)
    }

    /// Marks one entry read, shown at once, then sends `prompt_log.mark_read` to its machine.
    /// Guests have read-only access to `prompt_log.list` and never call `prompt_log.mark_read`.
    func markRead(_ item: PromptLogItem, client: HerdrClient) {
        guard !client.actsAsGuest, item.entry.canMarkRead else { return }
        send([PromptLogMark(machineAlias: item.machineAlias, ids: [item.entry.id])], client: client)
    }

    /// Marks every unread finished entry shown read across all machines. With guest prompts
    /// included that is `prompt_log.mark_read { all: true }`; with them hidden it names the
    /// shown entries, so guest prompts the owner cannot see stay unread. Either way only the
    /// entries shown now show read until a read confirms it: a reply that finishes after the
    /// write stays new. Skipped for guest connections.
    func markAllRead(client: HerdrClient) {
        guard !client.actsAsGuest else { return }
        let shown = PromptLogMark.apply(pendingMarks.map(\.mark), to: batchesByMachine)
        send(PromptLogMark.markAll(Array(shown.values), includeGuests: lastIncludeGuests),
             client: client)
    }

    /// `paneID`'s chat is the one the owner sees, the app active: each finished reply it shows
    /// on screen marks its prompt read, once while it stays shown (`PromptLogAutoRead`). Called
    /// again as the board changes. Another chat starts over, as hiding does (`chatHidden`).
    /// Skipped for guest connections (`prompt_log.mark_read` is owner-only).
    func chatShown(paneID: String, model: ChatModel, client: HerdrClient) {
        guard !client.actsAsGuest else { return }
        if let seen, seen.model !== model { seen.model.onSeenChange = nil }
        if seen?.paneID != paneID { autoRead = PromptLogAutoRead() }
        let stillShown = seen.map { $0.paneID == paneID && $0.model === model } ?? false
        seen = SeenChat(paneID: paneID, model: model, agents: roster, client: client,
                        since: stillShown ? seen!.since : SeenClock.now)
        model.onSeenChange = { [weak self] in self?.queueSeenRead() }
        queueSeenRead()
    }

    /// The home's roster changed. The shown chat, if any, reads again against it, as it
    /// would on being shown again (the same chat keeps its `since`).
    func updateRoster(_ agents: [AgentInfo]) {
        guard agents != roster else { return }
        roster = agents
        guard let shown = seen else { return }
        seen = SeenChat(paneID: shown.paneID, model: shown.model, agents: agents,
                        client: shown.client, since: shown.since)
        queueSeenRead()
    }

    /// `paneID`'s chat no longer shows (another view, another pane, the app not active), so a
    /// reply herdr refused is tried again when it shows again. A chat that took over stays.
    func chatHidden(paneID: String) {
        guard let seen, seen.paneID == paneID else { return }
        seen.model.onSeenChange = nil
        self.seen = nil
        autoRead = PromptLogAutoRead()
        seenReadDue?.cancel()
        seenReadDue = nil
    }

    /// The shown chat changed (`ChatModel.onSeenChange`): read it once the main queue's turn
    /// ends, after the layout pass's other geometry callbacks. Whatever their order, a reply
    /// counts only once its row's sample has held, current, for the dwell
    /// (`PromptLogRowSample.isSeen`), so a row sampled under a cover about to be replaced is
    /// outdated before it could count.
    private func queueSeenRead() {
        guard !seenReadQueued else { return }
        seenReadQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            seenReadQueued = false
            readSeenReplies()
        }
    }

    /// Marks read the replies the shown chat shows, over the log as shown. Only a fresh read
    /// of the session counts (`ChatModel.transcriptLanded`), and only rows sampled from the
    /// turns it holds now under the composer's cover now that held for the dwell
    /// (`PromptLogSeenChat`): a reply replaced in place since, or one the composer grew over
    /// since, is seen only once its row reports again and holds. A row still within its dwell
    /// schedules a read for when it matures, so it is marked with no further event.
    private func readSeenReplies() {
        seenReadDue?.cancel()
        seenReadDue = nil
        guard let seen, seen.model.transcriptLanded, !seen.model.seenReplies.isEmpty else { return }
        let now = SeenClock.now
        let chat = PromptLogSeenChat(paneID: seen.paneID, entries: seen.model.store.entries,
                                     revision: seen.model.turnsRevision,
                                     cover: seen.model.composerCover,
                                     drawnReplies: seen.model.seenReplies,
                                     since: max(seen.since, seen.model.seenSince), now: now)
        if let due = chat.pendingUntil {
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.readSeenReplies() } }
            seenReadDue = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, due - now), execute: work)
        }
        guard !chat.drawsNothing else { return }
        let batches = Array(PromptLogMark.apply(pendingMarks.map(\.mark), to: batchesByMachine).values)
        let items = autoRead.next(chat, batches: batches, agents: seen.agents)
        send(PromptLogAutoRead.marks(items), client: seen.client)
    }

    /// Shows `marks` read, sends them, drops the refused ones and keeps the ones herdr took until
    /// a read started after confirms them, then reads the log again (a saved machine's change
    /// raises no event here).
    private func send(_ marks: [PromptLogMark], client: HerdrClient) {
        guard !marks.isEmpty, !client.actsAsGuest else { return }
        markSends += 1
        let sendID = markSends
        pendingMarks += marks.map { PromptLogPendingMark(mark: $0, send: sendID) }
        rebuildBoard()
        Task {
            let taken = await withTaskGroup(of: PromptLogMark?.self) { group -> [PromptLogMark] in
                for mark in marks {
                    group.addTask {
                        do {
                            if mark.all {
                                try await client.promptLogMarkRead(machine: mark.machineAlias, all: true)
                            } else {
                                try await client.promptLogMarkRead(machine: mark.machineAlias, ids: mark.ids)
                            }
                            return mark
                        } catch {
                            return nil
                        }
                    }
                }
                var out: [PromptLogMark] = []
                for await result in group {
                    if let result { out.append(result) }
                }
                return out
            }
            self.sequence += 1
            let acked = self.sequence
            self.pendingMarks = self.pendingMarks.compactMap { pending in
                guard pending.send == sendID else { return pending }
                guard taken.contains(pending.mark) else { return nil }
                var settled = pending
                settled.acked = acked
                return settled
            }
            self.rebuildBoard()
            let markedAliases = Set(marks.map { $0.machineAlias ?? "" })
            await self.refresh(client: client, machines: self.lastMachines,
                               includeGuests: self.lastIncludeGuests,
                               onlyAliases: markedAliases)
        }
    }

    /// Runs the `prompt_log.changed` subscription alongside a 30 s ambient backstop poll until
    /// cancelled. The poll reads the machines `machines` names then; the subscription, the
    /// connected one. Both use the latest guest-inclusion preference passed to `refresh`.
    /// While a failed ping left support unknown, the backstop alone runs, asking again, and the
    /// subscription starts once support is confirmed.
    func runLiveLoop(client: HerdrClient, machines: @escaping @MainActor () -> [GuestMachine]) async {
        while !supported {
            guard supportUnknown, !Task.isCancelled else { return }
            try? await Task.sleep(nanoseconds: Self.backstopNanoseconds)
            if Task.isCancelled { return }
            await poll(client: client, machines: machines)
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.runEventStream(client: client) }
            group.addTask { await self.runAmbientPoll(client: client, machines: machines) }
        }
    }

    /// One backstop poll: a failed read of the saved machines first, so the machines it names
    /// are read at once (herdrup#1596).
    func poll(client: HerdrClient, machines: @MainActor () -> [GuestMachine]) async {
        if reads.savedMachinesFailed { await readSavedMachines(client: client) }
        await refresh(client: client, machines: machines(), includeGuests: lastIncludeGuests)
    }

    /// The ambient backstop poll's interval (30 s).
    private static let backstopNanoseconds: UInt64 = 30_000_000_000

    private func runAmbientPoll(client: HerdrClient, machines: @MainActor () -> [GuestMachine]) async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: Self.backstopNanoseconds)
            if Task.isCancelled { return }
            await poll(client: client, machines: machines)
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
                        // `prompt_log.changed` is local to the connected herdr (never relayed from
                        // peers), so only refresh the local machine instead of fanning out to peers.
                        await refresh(client: client, machines: lastMachines,
                                      includeGuests: lastIncludeGuests, onlyAliases: [""])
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

    /// Builds what is shown from the last reads with the marks being sent over them; the badge
    /// is herdr's open/unread totals, entries on pages not read included.
    private func rebuildBoard() {
        let shown = Array(PromptLogMark.apply(pendingMarks.map(\.mark), to: batchesByMachine).values)
        board = PromptLogBoard.build(from: shown, includeGuests: lastIncludeGuests)
        badgeCount = shown.reduce(0) { $0 + $1.badgeCount(includeGuests: lastIncludeGuests) }
    }

    private static func isMissingFeature(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        return api.code == "unsupported" || api.isUnknownMethod
    }
}

// MARK: - Top bar / header capsule button

/// Shared clock button + popover/sheet presentation shell used by both the cross-agent
/// `PromptLogToolbarButton` (with open/unread badge) and the per-agent
/// `AgentPromptHistoryToolbarButton`.
struct PromptHistoryClockButton<SheetContent: View>: View {
    @Binding var isPresented: Bool
    var badgeCount: Int = 0
    var inSectionBar: Bool
    var identifier: String
    var accessibilityHintText: String? = nil
    @ViewBuilder let sheetContent: () -> SheetContent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button { isPresented = true } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "clock")
                    .font(.system(size: DesignTokens.Text.Placeholder.size, weight: .medium))
                    .foregroundStyle(Palette.text)
                if badgeCount > 0 {
                    badge(badgeCount)
                        .offset(x: 9, y: -8)
                        .transition(AppMotion.badgeTransition(reduceMotion: reduceMotion))
                }
            }
            .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: badgeCount)
            .modifier(SlotModifier(inSectionBar: inSectionBar))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel("Prompt history")
        .accessibilityValue(badgeCount > 0 ? "\(badgeCount)" : "")
        .accessibilityHint(accessibilityHintText ?? "")
        .accessibilityIdentifier(identifier)
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            sheetContent()
                // iPad: a popover about 320 wide (desktop `.popover`); iPhone: a sheet.
                .frame(idealWidth: 320, idealHeight: 520)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.medium, .large])
        }
        // Over the chat on iPhone (a sheet) and beside it on iPad (a popover): a reply
        // that lands under it is not seen (prompt history's read once seen).
        .coversChat(isPresented)
    }

    /// Matches `TerminalHomeView.tabBadge`: red capsule with white monospaced digits.
    private func badge(_ count: Int) -> some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.system(size: DesignTokens.Text.BadgeCount.size,
                          weight: DesignTokens.Text.BadgeCount.weight))
            .monospacedDigit()
            .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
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

/// How prompt history finds and opens a prompt's terminal: the whole board (archived agents
/// included), the live-pane census and the open action, made once by the Agents home and handed
/// to every prompt history button, so a row reads the same in Gram, a pane, Settings and Agents,
/// and its status always agrees with its Open (herdrup #1012).
struct PromptLogOpener {
    let agents: [AgentInfo]
    let livePaneIDs: Set<String>?
    /// Called only for a `.live` target.
    let open: (PromptLogItem, PromptLogTarget) -> Void

    func target(_ item: PromptLogItem) -> PromptLogTarget {
        item.target(in: agents, livePaneIDs: livePaneIDs)
    }
}

/// Clock button with red open+unread count badge. Observes `PromptLogStore` itself so badge
/// updates redraw only this button, not the surrounding section or tab host.
/// Presents `PromptLogSheet` as a bottom sheet on iPhone and a popover on iPad/Mac.
struct PromptLogToolbarButton: View {
    @ObservedObject var store: PromptLogStore
    let client: HerdrClient
    let opener: PromptLogOpener
    /// True inside a `SectionTopBar` (uses `.sectionBarSlot()`); false inside `PaneHeaderCapsule`
    /// or `GramView.headerTrailing` (uses fixed 40 × 44).
    var inSectionBar = true
    var identifier = "prompt-log-button"

    @State private var popoverSourceID = UUID().uuidString

    private var isPresented: Binding<Bool> {
        Binding(
            get: { store.isPopoverPresented(for: popoverSourceID) },
            set: { store.setPopoverPresented($0, for: popoverSourceID) }
        )
    }

    var body: some View {
        if store.supported {
            PromptHistoryClockButton(
                isPresented: isPresented,
                badgeCount: store.badgeCount,
                inSectionBar: inSectionBar,
                identifier: identifier
            ) {
                PromptLogSheet(
                    store: store,
                    client: client,
                    opener: PromptLogOpener(agents: opener.agents, livePaneIDs: opener.livePaneIDs) { item, target in
                        store.dismissPopover()
                        opener.open(item, target)
                    },
                    onClose: { store.dismissPopover() }
                )
            }
            .onDisappear {
                store.setPopoverPresented(false, for: popoverSourceID)
            }
        }
    }
}

// MARK: - D3 "Sections" sheet / popover

struct PromptLogSheet: View {
    @ObservedObject var store: PromptLogStore
    let client: HerdrClient
    let opener: PromptLogOpener
    let onClose: () -> Void

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showEarlier = false
    @State private var rowSwipes = RowSwipeController()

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
                                .transition(AppMotion.opacityTransition)
                            }
                        }
                        if let note = store.failureNote {
                            Text(note)
                                .font(Typography.app(13))
                                .foregroundStyle(Palette.textDim)
                                .padding(.horizontal, DesignTokens.Space.screenInset)
                                .padding(.top, DesignTokens.Space.stackLarge)
                                .accessibilityIdentifier("prompt-log-failure")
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
        // A container keeps its children's identifiers: without it the sheet's identifier
        // replaced theirs (Mark all read, the scroll view), and UI tests could not find them.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("prompt-log-sheet")
        .onAppear {
            // Detached from the sheet's view lifecycle so quickly dismissing the sheet does not
            // cancel the store's refresh or discard newer unread replies (#1452).
            Task { @MainActor in
                await store.refreshOnOpen(client: client)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Waiting on agents")
                .font(Typography.app(17, .semibold))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if store.board.hasUnreadReplies && !client.actsAsGuest {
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
            Text(store.emptyText)
                .font(Typography.app(15, .medium))
                .foregroundStyle(Palette.textDim)
                .multilineTextAlignment(.center)
                .padding(.horizontal, DesignTokens.Space.screenInset)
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
            withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) { showEarlier.toggle() }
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
                    .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.textFaint)
                    .rotationEffect(.degrees(showEarlier ? 90 : 0))
                    .animation(AgentFolderMotion.chevron(reduceMotion: reduceMotion), value: showEarlier)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: DesignTokens.Size.disclosureRow)
            .overlay(alignment: .top) {
                Rectangle().fill(Palette.hairlineQuiet).frame(height: 1 / displayScale)
                    .padding(.horizontal, 16)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.listRow)
        .accessibilityLabel("Earlier, \(count)")
        .accessibilityValue(showEarlier ? "expanded" : "collapsed")
        .accessibilityIdentifier("prompt-log-earlier")
    }

    private func row(for item: PromptLogItem) -> some View {
        // One resolution for the row's status and its Open (`PromptLogItem.target`).
        let target = opener.target(item)
        return PromptLogRow(
            item: item,
            target: target,
            swipes: rowSwipes,
            onMarkRead: { store.markRead(item, client: client) },
            onOpen: target.paneID == nil ? nil : { opener.open(item, target) }
        )
    }
}

private struct PromptLogRow: View {
    let item: PromptLogItem
    let target: PromptLogTarget
    let swipes: RowSwipeController
    let onMarkRead: () -> Void
    /// Nil when the prompt's terminal is archived, stopped or gone: nothing to open.
    let onOpen: (() -> Void)?

    private var agent: AgentInfo? { target.agent }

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
        switch target {
        case .live: break
        case .archived: prefix = "\(prefix) · Archived"
        case .unavailable: prefix = "\(prefix) · Unavailable"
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
        if let onOpen {
            actions.append(RowSwipeAction(
                title: "Open",
                systemImage: "arrow.up.right",
                tint: Palette.text,
                ink: Palette.ground,
                identifier: "prompt-log-swipe-open-\(entry.id)",
                action: onOpen
            ))
        }
        return actions
    }

    var body: some View {
        Group {
            if let onOpen {
                Button {
                    AppHaptics.impact(.light)
                    onOpen()
                } label: {
                    rowContent
                }
                .buttonStyle(.listRow)
            } else {
                rowContent
            }
        }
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

    private var rowContent: some View {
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
                    HStack(spacing: 6) {
                        if entry.canMarkRead {
                            Circle()
                                .fill(Palette.brand)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                        Text(ageText)
                            .font(Typography.app(12))
                            .foregroundStyle(Palette.textFaint)
                            .monospacedDigit()
                    }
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
        .background(hovered ? Palette.surface : Color.clear)
        .contentShape(Rectangle())
    }

    private var hoverActions: some View {
        HStack(spacing: 6) {
            if entry.canMarkRead {
                Button { onMarkRead() } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.text)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Palette.surfaceRaised))
                        .overlay(Circle().strokeBorder(Palette.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Mark read")
                .accessibilityLabel("Mark read")
                .accessibilityIdentifier("prompt-log-hover-mark-read-\(entry.id)")
            }
            if let onOpen {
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
