import HerdrKit
import SwiftUI

// Settings → Shared: everyone the owner has shared with, in the browser or in an AI app, across
// the connected machine and its federated peers, the links nobody has opened yet, and the
// activity log. One row per person, by the name the owner gave them, whatever machine they are
// on: stopping ends all of it.

@MainActor
final class GuestAccessModel: ObservableObject {
    struct LogLine: Identifiable {
        let id: String
        let entry: GuestAuditEntry
        let agentName: String?
        let device: String?
    }

    struct TroubledRelay: Identifiable {
        let machine: GuestMachine
        let status: GuestLinkStatus
        var id: GuestMachine { machine }
    }

    struct Failure: Identifiable {
        let machine: GuestMachine
        let message: String
        var id: String { machine.alias ?? "" }
        var text: String { "\(machine.label): \(message)" }
    }

    /// Everyone something is shared with, last used first.
    @Published private(set) var sharers: [Sharer] = []
    /// Counts what is shown, so a page can follow it.
    @Published private(set) var revision = 0
    private var people: [SharedChat] = []
    /// Share Gram flipped on a person page and not yet confirmed by a reload, by `shareKey`,
    /// so the switch shows the owner's latest choice while `guest.update` is in flight. Kept
    /// here, not in the page, so it outlives a page the owner leaves mid-flight.
    @Published var shareGramPending: [String: Bool] = [:]
    /// One `guest.update` per share at a time; quick flips collapse into the last choice.
    let shareGramSender = LatestValueSender<String, Bool>()
    private var invites: [SharedInvite] = []
    private var links: [SharedLink] = []
    /// The chats and the links shown are of one load, of all machines. Before that a link's
    /// state can be wrong, and ending a share would leave a part of it out.
    @Published private(set) var allLoaded = false
    private var loadedMachines: [GuestMachine] = []
    /// Why the AI apps are as last loaded, or not known at all.
    @Published private(set) var linksError: String?
    /// Why AI apps can be missing though their list loaded.
    @Published private(set) var linksNote: String?
    @Published private(set) var log: [LogLine] = []
    @Published private(set) var failures: [Failure] = []
    /// Machines whose people loaded but whose `guest.audit` failed: the log is unknown there,
    /// not empty, and must say so.
    @Published private(set) var logFailures: [Failure] = []
    /// Relay links that are trying and failing, worth telling the owner about.
    @Published private(set) var troubledRelays: [TroubledRelay] = []
    @Published private(set) var loaded = false

    private struct MachineResult {
        let machine: GuestMachine
        let listing: GuestListing?
        let entries: [GuestAuditEntry]
        let error: Error?
        let auditError: Error?
    }

    var summary: String {
        guard loaded else { return "" }
        let parts = summaryParts
        if parts.isEmpty {
            return failures.contains { $0.machine.alias == nil } ? "Unavailable" : "Nobody yet"
        }
        return parts.joined(separator: " · ")
    }

    /// "2 people", "3 agents", "1 folder", "1 unopened link": those there are, in this order.
    var summaryParts: [String] {
        var parts: [String] = []
        let withAccess = sharers.filter(\.hasAccess).count
        if withAccess > 0 {
            let singleAgents = Set(people.flatMap { item in
                item.person.grants.filter { $0.grant?.isFolder != true }.map {
                    "\(item.machine.alias ?? "")|\($0.grant?.terminalID ?? $0.grant?.agentName ?? $0.guestID)"
                }
            })
            let folders = Set(people.flatMap { item in
                item.person.grants.compactMap { grant -> String? in
                    guard let folderID = grant.grant?.folderID else { return nil }
                    return "\(item.machine.alias ?? "")|folder:\(folderID)"
                }
            })
            parts.append("\(withAccess) \(withAccess == 1 ? "person" : "people")")
            if !singleAgents.isEmpty {
                parts.append("\(singleAgents.count) agent\(singleAgents.count == 1 ? "" : "s")")
            }
            if !folders.isEmpty {
                parts.append("\(folders.count) folder\(folders.count == 1 ? "" : "s")")
            }
        }
        let unopened = sharers.reduce(0) { $0 + $1.unopened.count }
        if unopened > 0 { parts.append(GuestPeopleText.count(unopened, "unopened link")) }
        return parts
    }

    /// Bumped per load, so a slower earlier load (say, before `machine.status` answered and
    /// named more machines) cannot overwrite a newer one.
    private var generation = 0

    /// `savedMachinesFailure`: the saved machines could not be read, so `machines` may lack one.
    /// `machinesRead`: they were asked for; before, nothing can be ended.
    func load(client: HerdrClient, machines: [GuestMachine], machinesRead: Bool,
              savedMachinesFailure: Failure?) async {
        generation += 1
        let mine = generation
        if machines != loadedMachines { allLoaded = false }
        let shares = McpConnectRouter.shared.shares
        async let sharedLinks = Self.links(from: shares)
        let results = await withTaskGroup(of: (Int, MachineResult).self) { group in
            for (index, machine) in machines.enumerated() {
                group.addTask {
                    do {
                        let listing = try await client.guestList(machine: machine.alias)
                        do {
                            let entries = try await client.guestAudit(limit: 100, machine: machine.alias)
                            return (index, MachineResult(machine: machine, listing: listing, entries: entries,
                                                         error: nil, auditError: nil))
                        } catch {
                            return (index, MachineResult(machine: machine, listing: listing, entries: [],
                                                         error: nil, auditError: error))
                        }
                    } catch {
                        return (index, MachineResult(machine: machine, listing: nil, entries: [],
                                                     error: error, auditError: nil))
                    }
                }
            }
            var out: [(Int, MachineResult)] = []
            for await result in group { out.append(result) }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
        guard mine == generation else { return }
        // At first the people show without waiting for the gateway.
        if !loaded { apply(results, savedMachinesFailure: savedMachinesFailure) }
        let answer = await sharedLinks
        let signedIn = await shares.isSignedIn()
        guard mine == generation, !Task.isCancelled else { return }
        switch answer {
        case .success(let links):
            self.links = links
            linksError = nil
            McpConnectRouter.shared.sharedListRefreshed()
        case .failure(let error):
            linksError = Self.describe(error)
        }
        linksNote = signedIn ? nil : "Sign in to HerdrUp to see AI apps shared from another device."
        loadedMachines = machines
        allLoaded = machinesRead
        apply(results, savedMachinesFailure: savedMachinesFailure)
    }

    /// What couldn't be looked for, for the endings of a link.
    var missed: ShareEnding.Missed {
        ShareEnding.Missed(apps: linksError,
                           chats: failures.isEmpty ? nil : failures.map(\.text).joined(separator: "; "))
    }

    private nonisolated static func links(from shares: any ShareBackend) async -> Result<[SharedLink], Error> {
        do { return .success(try await shares.list()) } catch { return .failure(error) }
    }

    private func regroup() {
        sharers = Sharer.group(chats: people, invites: invites, links: links,
                               nowMs: UInt64(Date().timeIntervalSince1970 * 1000), complete: allLoaded && failures.isEmpty)
        revision &+= 1
    }

    // MARK: Ending

    private nonisolated static func describe(_ error: Error) -> String {
        error is APIError ? GuestAdminError.message(error) : McpConnectModel.describeError(error)
    }

    /// Ends each one, whatever fails, and returns a line for each that is still there. Trying
    /// again is safe: what is gone already counts as ended. The caller reloads.
    func stop(_ endings: [ShareEnding], client: HerdrClient) async -> [String] {
        let shares = McpConnectRouter.shared.shares
        let failures = await ShareEnding.run(endings, describe: Self.describe) { target in
            switch target {
            case .app(let link):
                try await shares.stop(id: link.id, machines: link.machines)
            case .unchecked(let reason):
                throw McpGatewayError.message(reason)
            case .invite(let item):
                try await Self.ending {
                    try await client.guestCancelInvite(item.invite.inviteID, machine: item.machine.alias)
                }
            case .chat(let item):
                for target in item.person.revokeTargets {
                    try await Self.ending { try await client.guestRevoke(target, machine: item.machine.alias) }
                }
            }
        }
        // Settings → AI apps lists the same connections.
        McpConnectRouter.shared.notifyApproved()
        return failures
    }

    private nonisolated static func ending(_ end: () async throws -> Void) async throws {
        do {
            try await end()
        } catch let api as APIError where api.code == "guest_not_found" {
            return
        }
    }

    private func apply(_ results: [MachineResult], savedMachinesFailure: Failure?) {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        var people: [SharedChat] = []
        var invites: [SharedInvite] = []
        var log: [LogLine] = []
        var failures: [Failure] = []
        var logFailures: [Failure] = []
        var relays: [TroubledRelay] = []
        for result in results {
            if let error = result.error {
                // A peer without guest support (or an old daemon) simply has nobody to list.
                if !Self.isMissingFeature(error) || result.machine.alias == nil {
                    failures.append(Failure(machine: result.machine, message: GuestAdminError.message(error)))
                }
                // A failed list says nothing about who has access: keep whom the machine
                // listed last, so an open person page stays (with its error) instead of
                // closing as if they were removed.
                people += self.people.filter { $0.machine == result.machine }.map {
                    SharedChat(person: $0.person, machine: $0.machine, stale: true)
                }
                continue
            }
            guard let listing = result.listing else { continue }
            if let auditError = result.auditError {
                logFailures.append(Failure(machine: result.machine, message: GuestAdminError.message(auditError)))
            }
            people += listing.people.map { SharedChat(person: $0, machine: result.machine) }
            invites += listing.pendingInvites(nowMs: nowMs).map { SharedInvite(invite: $0, machine: result.machine) }
            if let link = listing.link, link.state == .retrying {
                relays.append(TroubledRelay(machine: result.machine, status: link))
            }
            let byID = Dictionary(listing.guests.map { ($0.guestID, $0) }, uniquingKeysWith: { first, _ in first })
            for (index, entry) in result.entries.enumerated() {
                let guest = entry.guestID.flatMap { byID[$0] }
                log.append(LogLine(
                    id: "\(result.machine.alias ?? "")|\(entry.tsMs)|\(index)",
                    entry: entry,
                    agentName: entry.agentName ?? guest?.grant?.displayTitle ?? entry.pane,
                    device: guest.flatMap { Self.deviceName(entry.fingerprint, in: $0) }))
            }
        }
        // Keep one row per machine without losing an independent directory failure.
        if let directory = savedMachinesFailure {
            if let index = failures.firstIndex(where: { $0.id == directory.id }) {
                let guest = failures[index]
                if guest.message != directory.message {
                    failures[index] = Failure(machine: guest.machine,
                                              message: "\(guest.message)\nSaved machines: \(directory.message)")
                }
            } else {
                failures.append(directory)
            }
        }
        self.people = people.sorted { ($0.person.lastSeenMs ?? 0) > ($1.person.lastSeenMs ?? 0) }
        self.invites = invites.sorted { ($0.invite.createdMs ?? 0) > ($1.invite.createdMs ?? 0) }
        self.log = log.sorted { $0.entry.tsMs > $1.entry.tsMs }
        self.failures = failures
        self.logFailures = logFailures
        self.troubledRelays = relays
        loaded = true
        regroup()
    }

    func sharer(name: String) -> Sharer? {
        sharers.first { $0.name == name }
    }

    /// Why the machine's last load failed, if it did.
    func failure(on machine: GuestMachine) -> Failure? {
        failures.first { $0.machine == machine }
    }

    /// The key a Share Gram flip is tracked by: one share on one machine.
    static func shareKey(_ guest: GuestRecord, on machine: GuestMachine) -> String {
        "\(machine.alias ?? "")|\(guest.guestID)"
    }

    /// The device a log entry came from: an account-bound share's entries carry the key of
    /// whichever of the person's devices acted, which may be one added after the share's
    /// own `device`.
    private static func deviceName(_ fingerprint: String?, in guest: GuestRecord) -> String? {
        if let fingerprint, let added = guest.devices.first(where: { $0.fingerprint == fingerprint }) {
            return added.device
        }
        return guest.device.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func isMissingFeature(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        return api.code == "unsupported" || api.isUnknownMethod
    }
}

/// The Shared detail body.
struct GuestAccessSection: View {
    let client: HerdrClient
    @ObservedObject var model: GuestAccessModel
    let reload: () async -> Void

    @AppStorage(GuestOwnerName.storageKey) private var ownerName = ""
    @FocusState private var ownerNameFocused: Bool
    @State private var actionError: String?
    /// The links being cancelled, by id.
    @State private var cancelling: Set<String> = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GuestStyle.sectionLabel("PEOPLE", top: 6)
            peopleCard
            if let error = model.linksError {
                note("Couldn't load who uses AI apps: \(error)", tint: Palette.waiting)
            } else if let missing = model.linksNote, !model.sharers.isEmpty {
                note(missing, tint: Palette.textDim)
            }
            ForEach(model.troubledRelays) { relay in
                note("Relay link on \(relay.machine.label) is retrying"
                     + (relay.status.lastError.map { ": \($0)" } ?? ""), tint: Palette.waiting)
            }
            ForEach(model.failures) { failure in
                note(failure.text, tint: Palette.waiting)
            }
            GuestStyle.sectionLabel("ACTIVITY LOG")
            logCard
            GuestStyle.sectionLabel("YOUR NAME")
            ownerNameField
        }
        // The person page is pushed on the stack Shared sits in: Settings' own on
        // iPhone, the one `sharedAccessDetail` gives the iPad detail column.
        .navigationDestination(for: GuestPersonRoute.self) { route in
            GuestPersonPage(client: client, model: model, name: route.name, reload: reload)
        }
        .alert("Shared", isPresented: $actionError.isPresent()) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    // MARK: People

    /// Who has access, then the links of those who don't yet.
    @ViewBuilder private var peopleCard: some View {
        let people = model.sharers.filter(\.hasAccess)
        let waiting = model.sharers.filter { !$0.hasAccess }
            .flatMap { sharer in sharer.unopened.map { (name: sharer.name, link: $0) } }
        Group {
            if model.sharers.isEmpty {
                GuestStyle.card {
                    Text(model.allLoaded ? "Nobody has access. Share an agent from its ••• menu, or long-press a folder."
                                      : "Loading…")
                        .font(Typography.app(14)).foregroundStyle(Palette.textFaint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 14)
                }
                .transition(AppMotion.opacityTransition)
            } else {
                GuestStyle.card {
                    ForEach(Array(people.enumerated()), id: \.element.id) { index, person in
                        if index > 0 { GuestStyle.divider }
                        personRow(person)
                    }
                    ForEach(Array(waiting.enumerated()), id: \.element.link.id) { index, item in
                        if index > 0 || !people.isEmpty { GuestStyle.divider }
                        linkRow(item.link, name: item.name)
                    }
                }
                .transition(AppMotion.opacityTransition)
            }
        }
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: model.allLoaded)
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: model.sharers.map(\.id))
    }

    /// One person: what they can use and how, and when they last did. Everything else (Share
    /// Gram, removing one thing, stopping all of it) is on their page.
    private func personRow(_ person: Sharer) -> some View {
        let state = GuestPresence(lastSeenMs: person.lastUsedMs)
        return NavigationLink(value: GuestPersonRoute(name: person.name)) {
            HStack(alignment: .center, spacing: 12) {
                GuestInitialTile(name: person.name, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(person.name).font(Typography.app(16, .semibold)).foregroundStyle(Palette.text)
                    ForEach(person.chats) { chat in
                        Text(GuestPeopleText.agents(chat.person, on: chat.machine))
                            .font(Typography.app(13)).foregroundStyle(Palette.textDim).lineLimit(2)
                        Text(GuestPeopleText.devices(chat.person))
                            .font(Typography.app(13)).foregroundStyle(Palette.textDim).lineLimit(2)
                    }
                    ForEach(person.apps) { app in
                        Text("\(app.appName) · \(app.detail)")
                            .font(Typography.app(13)).foregroundStyle(Palette.textDim).lineLimit(2)
                    }
                    ForEach(person.unopened) { link in
                        Text(link.state).font(Typography.app(13)).foregroundStyle(Palette.textFaint)
                    }
                    HStack(spacing: 6) {
                        Circle().fill(state.color).frame(width: 8, height: 8)
                        Text(state.text).font(Typography.machine(12)).foregroundStyle(Palette.textFaint)
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.textFaint)
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.listRow)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("guest-person-\(person.name)")
    }

    /// A link nobody opened, for someone who has nothing else yet.
    private func linkRow(_ link: UnopenedLink, name: String) -> some View {
        HStack(spacing: DesignTokens.Space.stackLarge) {
            GuestInitialTile(name: name, size: 36)
            GuestLinkRow(link: link, title: name, busy: cancelling.contains(link.id),
                         enabled: model.allLoaded) {
                Task { await cancel(link) }
            }
        }
        .padding(.horizontal, DesignTokens.Space.screenInset).padding(.vertical, 14)
    }

    private func cancel(_ link: UnopenedLink) async {
        guard cancelling.insert(link.id).inserted else { return }
        defer { cancelling.remove(link.id) }
        let failures = await model.stop(ShareEnding.of(link, missed: model.missed), client: client)
        await reload()
        if !failures.isEmpty { actionError = failures.joined(separator: "\n") }
    }

    // MARK: Log

    /// A failed `guest.audit` is a row of its own, never the empty state: "nothing yet" would
    /// claim a guest did nothing when the log simply could not be read.
    @ViewBuilder private var logCard: some View {
        Group {
            if model.log.isEmpty && model.logFailures.isEmpty {
                GuestStyle.card {
                    Text(model.loaded ? "No activity yet."
                                      : "Loading…")
                        .font(Typography.app(14)).foregroundStyle(Palette.textFaint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 14)
                }
                .transition(AppMotion.opacityTransition)
            } else {
                GuestStyle.card {
                    ForEach(Array(model.logFailures.enumerated()), id: \.element.id) { index, failure in
                        if index > 0 { GuestStyle.divider }
                        logFailureRow(failure)
                    }
                    ForEach(Array(model.log.enumerated()), id: \.element.id) { index, line in
                        if index > 0 || !model.logFailures.isEmpty { GuestStyle.divider }
                        GuestLogRow(line: line)
                    }
                }
                .transition(AppMotion.opacityTransition)
            }
        }
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: model.loaded)
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: model.log.count)
    }

    private func logFailureRow(_ failure: GuestAccessModel.Failure) -> some View {
        let source = failure.machine.alias == nil ? "" : " from \(failure.machine.label)"
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12)).foregroundStyle(Palette.waiting)
            Text("Couldn't load the activity log\(source): \(failure.message)")
                .font(Typography.app(13.5)).foregroundStyle(Palette.textDim)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("guest-log-failure")
    }

    // MARK: Your name

    private var ownerNameField: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("", text: $ownerName, prompt: Text("Your name").foregroundStyle(Palette.textFaint))
                .textInputAutocapitalization(.words).autocorrectionDisabled()
                .focused($ownerNameFocused)
                .herdrField(focused: ownerNameFocused)
                .accessibilityIdentifier("guest-settings-owner-name")
            Text("Shown on new links as “Shared by \(GuestOwnerName.normalized(ownerName) ?? "you")”.")
                .font(Typography.app(12.5)).foregroundStyle(Palette.textFaint)
                .padding(.horizontal, 2)
        }
        .padding(.horizontal, 16)
    }

    private func note(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(Typography.app(12.5)).foregroundStyle(tint)
            .padding(.horizontal, 18).padding(.top, 8)
    }

}

/// A link nobody opened yet: whose or in which state, what it gives, and its Cancel button.
struct GuestLinkRow: View {
    let link: UnopenedLink
    /// The person's name, on a list of several people.
    let title: String?
    var name: String { title ?? link.invite?.invite.name ?? link.app?.name ?? "" }
    let busy: Bool
    let enabled: Bool
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: DesignTokens.Space.stackLarge) {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                if let title {
                    Text(title).font(Typography.app(16, .semibold)).foregroundStyle(Palette.text)
                    Text(state).font(Typography.app(13)).foregroundStyle(Palette.textDim)
                } else {
                    Text(state).font(Typography.app(15, .semibold)).foregroundStyle(Palette.text)
                }
                Text(GuestPeopleText.link(link))
                    .font(Typography.app(13)).foregroundStyle(Palette.textFaint)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button("Cancel link", action: cancel)
                .buttonStyle(.capsule(.secondary, .compact, busy: busy))
                .disabled(busy || !enabled)
                .accessibilityLabel("Cancel link for \(name)")
                .accessibilityIdentifier("guest-cancel-\(name)")
        }
    }

    private var state: String {
        link.state + (link.expiresMs.map { ", expires \(GuestPresence.day($0))" } ?? "")
    }
}

/// One activity-log entry: who did what to which agent, when, and from which key.
struct GuestLogRow: View {
    let line: GuestAccessModel.LogLine

    private var entry: GuestAuditEntry { line.entry }
    private var who: String { entry.name ?? "A guest" }
    private var agent: String { line.agentName ?? "the agent" }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                headline.lineLimit(1)
                Spacer(minLength: 8)
                Text(GuestPresence.clock(entry.tsMs))
            }
            .font(Typography.machine(12, .medium)).foregroundStyle(Palette.textFaint)
            bodyText
            if let fingerprint = entry.fingerprint {
                Text("key " + ([fingerprint, keySource].compactMap { $0 }.joined(separator: " · ")))
                    .font(Typography.machine(11.5)).foregroundStyle(Palette.textFaint)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("guest-log-entry")
    }

    private var name: Text {
        Text(who).foregroundStyle(GuestStyle.label).fontWeight(.semibold)
    }

    /// Where the key comes from: the device, or for a device just added, the account that
    /// vouched for it (the body already names the device).
    private var keySource: String? {
        entry.event == .deviceAdded ? "from \(who)'s account" : line.device
    }

    private var headline: Text {
        switch entry.event {
        case .prompt, .upload: return Text("\(name) → \(agent)")
        case .accepted: return Text("\(name) joined")
        case .connected: return Text("\(name) connected")
        case .denied: return Text("\(name) was refused")
        case .paused: return Text("\(name) paused")
        case .revoked: return Text("\(name) revoked")
        case .deviceAdded: return Text("\(name) added a device")
        case .deviceRemoved: return Text("\(name) lost a device")
        case .other(let raw): return Text("\(name) \(raw)")
        }
    }

    @ViewBuilder private var bodyText: some View {
        switch entry.event {
        case .prompt:
            Text(entry.text ?? "").font(Typography.app(13.5)).foregroundStyle(Palette.text)
                .lineSpacing(2).lineLimit(6)
        case .deviceAdded:
            Text(entry.text ?? line.device ?? "A new device").font(Typography.app(13.5)).foregroundStyle(Palette.text)
        case .upload:
            let size = entry.file?.size.map {
                Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .memory))
                    .font(Typography.machine(12)).foregroundStyle(Palette.textFaint)
            }
            HStack(spacing: 6) {
                Text("📎 \(entry.file?.name ?? "a file")").font(Typography.app(13.5)).foregroundStyle(Palette.text)
                if let size { size }
            }
        default:
            if let detail {
                Text(detail).font(Typography.app(13.5)).foregroundStyle(Palette.textDim)
            }
        }
    }

    private var detail: String? {
        switch entry.event {
        case .accepted: return "Accepted your invite"
        case .connected: return "Opened \(agent)"
        case .denied: return "Blocked \(entry.method ?? "a request")"
        case .paused: return "\(agent) left the foreground, so the stream paused"
        case .revoked: return "Access revoked"
        case .deviceRemoved: return "You removed \(line.device ?? "a device"): it can't open \(agent) any more"
        case .prompt, .upload, .deviceAdded, .other: return nil
        }
    }
}

/// Plain-language presence and times for the Shared screen.
enum GuestPresence {
    /// Seen within this window reads as "active".
    static let activeWindowMs: UInt64 = 5 * 60 * 1000

    case active(ago: String), idle(ago: String), neverConnected

    init(lastSeenMs: UInt64?, now: Date = Date()) {
        guard let lastSeenMs else {
            self = .neverConnected
            return
        }
        let nowMs = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        let age = nowMs > lastSeenMs ? nowMs - lastSeenMs : 0
        let ago = Self.ago(seconds: Double(age) / 1000)
        self = age <= Self.activeWindowMs ? .active(ago: ago) : .idle(ago: ago)
    }

    var text: String {
        switch self {
        case .active(let ago): return "active · \(ago)"
        case .idle(let ago): return "last active \(ago)"
        case .neverConnected: return "not connected yet"
        }
    }

    /// One device's last use on a person page: "active now", "2 h ago".
    var deviceText: String {
        switch self {
        case .active: return "active now"
        case .idle(let ago): return ago
        case .neverConnected: return "not connected yet"
        }
    }

    /// A person page's status line, naming the device seen last when herdr can tell.
    func headline(on device: String?) -> String {
        let place = device.map { " on \($0)" } ?? ""
        switch self {
        case .active: return "Active now" + place
        case .idle(let ago): return "Last active \(ago)" + place
        case .neverConnected: return "Not connected yet"
        }
    }

    var color: Color {
        switch self {
        case .active: return Palette.done
        case .idle, .neverConnected: return Palette.textFaint
        }
    }

    static func ago(seconds: Double) -> String {
        let s = Int(max(0, seconds))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60) min ago" }
        if s < 86_400 { return "\(s / 3600) h ago" }
        return "\(s / 86_400) d ago"
    }

    /// "25 Nov": the day a share began, a device was added or a link expires; "25 November"
    /// with `month: "MMMM"`.
    static func day(_ ms: UInt64, month: String = "MMM") -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d \(month)"
        return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// "11:42" today, "Sep 27 11:42" before that.
    static func clock(_ ms: UInt64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "MMM d HH:mm"
        return formatter.string(from: date)
    }
}
