import HerdrKit
import SwiftUI

// Settings → Shared access: everyone the owner has shared an agent with, across the connected
// machine and its federated peers, the invites nobody has used yet, and the activity log.
// Each machine lists its own people: the same account on two machines is two people, and
// removing one acts on that machine only (owner decision, 2026-11-25).

@MainActor
final class GuestAccessModel: ObservableObject {
    /// One person on one machine: their shares there and the devices that may use them.
    struct Person: Identifiable {
        let person: GuestPerson
        let machine: GuestMachine
        /// The machine's last `guest.list` failed, so this is the person as last loaded:
        /// they may be gone or changed, and the failure is in `failures`.
        var stale = false
        var id: String { "\(machine.alias ?? "")|\(person.id)" }
    }

    struct Invite: Identifiable {
        let invite: GuestInviteRecord
        let machine: GuestMachine
        var id: String { "\(machine.alias ?? "")|\(invite.inviteID)" }
    }

    struct LogLine: Identifiable {
        let id: String
        let entry: GuestAuditEntry
        let agentName: String?
        let device: String?
    }

    struct TroubledLink: Identifiable {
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

    @Published private(set) var people: [Person] = []
    /// Share Gram flipped on a person page and not yet confirmed by a reload, by `shareKey`,
    /// so the switch shows the owner's latest choice while `guest.update` is in flight. Kept
    /// here, not in the page, so it outlives a page the owner leaves mid-flight.
    @Published var shareGramPending: [String: Bool] = [:]
    /// One `guest.update` per share at a time; quick flips collapse into the last choice.
    let shareGramSender = LatestValueSender<String, Bool>()
    @Published private(set) var invites: [Invite] = []
    @Published private(set) var log: [LogLine] = []
    @Published private(set) var failures: [Failure] = []
    /// Machines whose people loaded but whose `guest.audit` failed: the log is unknown there,
    /// not empty, and must say so.
    @Published private(set) var logFailures: [Failure] = []
    /// Relay links that are trying and failing, worth telling the owner about.
    @Published private(set) var troubledLinks: [TroubledLink] = []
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
        if people.isEmpty && invites.isEmpty {
            return failures.contains { $0.machine.alias == nil } ? "Unavailable" : "Nobody yet"
        }
        var parts: [String] = []
        if !people.isEmpty {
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
            parts.append("\(people.count) \(people.count == 1 ? "person" : "people")")
            if !singleAgents.isEmpty {
                parts.append("\(singleAgents.count) agent\(singleAgents.count == 1 ? "" : "s")")
            }
            if !folders.isEmpty {
                parts.append("\(folders.count) folder\(folders.count == 1 ? "" : "s")")
            }
        }
        if !invites.isEmpty {
            parts.append("\(invites.count) invite\(invites.count == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ")
    }

    /// Bumped per load, so a slower earlier load (say, before `machine.status` answered and
    /// named more machines) cannot overwrite a newer one.
    private var generation = 0

    /// `savedMachinesFailure`: the saved machines could not be read, so `machines` may lack one.
    func load(client: HerdrClient, machines: [GuestMachine], savedMachinesFailure: Failure?) async {
        generation += 1
        let mine = generation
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
        apply(results, savedMachinesFailure: savedMachinesFailure)
    }

    private func apply(_ results: [MachineResult], savedMachinesFailure: Failure?) {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        var people: [Person] = []
        var invites: [Invite] = []
        var log: [LogLine] = []
        var failures: [Failure] = []
        var logFailures: [Failure] = []
        var links: [TroubledLink] = []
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
                    Person(person: $0.person, machine: $0.machine, stale: true)
                }
                continue
            }
            guard let listing = result.listing else { continue }
            if let auditError = result.auditError {
                logFailures.append(Failure(machine: result.machine, message: GuestAdminError.message(auditError)))
            }
            people += listing.people.map { Person(person: $0, machine: result.machine) }
            invites += listing.pendingInvites(nowMs: nowMs).map { Invite(invite: $0, machine: result.machine) }
            if let link = listing.link, link.state == .retrying {
                links.append(TroubledLink(machine: result.machine, status: link))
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
        self.troubledLinks = links
        loaded = true
    }

    func person(id: String) -> Person? {
        people.first { $0.id == id }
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

/// The Shared access detail body.
struct GuestAccessSection: View {
    let client: HerdrClient
    @ObservedObject var model: GuestAccessModel
    let reload: () async -> Void

    @AppStorage(GuestOwnerName.storageKey) private var ownerName = ""
    @FocusState private var ownerNameFocused: Bool
    @State private var actionError: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GuestStyle.sectionLabel("PEOPLE", top: 6)
            peopleCard
            if model.people.contains(where: { $0.person.accountBound }) {
                note("Removing a person removes all their devices.",
                     tint: Palette.textFaint)
            }
            ForEach(model.troubledLinks) { link in
                note("Relay link on \(link.machine.label) is retrying"
                     + (link.status.lastError.map { ": \($0)" } ?? ""), tint: Palette.waiting)
            }
            ForEach(model.failures) { failure in
                note(failure.text, tint: Palette.waiting)
            }
            if !model.invites.isEmpty {
                GuestStyle.sectionLabel("PENDING INVITES")
                invitesCard
            }
            GuestStyle.sectionLabel("ACTIVITY LOG")
            logCard
            GuestStyle.sectionLabel("YOUR NAME")
            ownerNameField
        }
        // The person page is pushed on the stack Shared access sits in: Settings' own on
        // iPhone, the one `sharedAccessDetail` gives the iPad detail column.
        .navigationDestination(for: GuestPersonRoute.self) { route in
            GuestPersonPage(client: client, model: model, personID: route.id, reload: reload)
        }
        .alert("Shared access", isPresented: $actionError.isPresent()) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    // MARK: People

    @ViewBuilder private var peopleCard: some View {
        Group {
            if model.people.isEmpty {
                GuestStyle.card {
                    Text(model.loaded ? "Nobody has access. Share an agent from its ••• menu, or long-press a folder."
                                      : "Loading…")
                        .font(Typography.app(14)).foregroundStyle(Palette.textFaint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 14)
                }
                .transition(AppMotion.opacityTransition)
            } else {
                GuestStyle.card {
                    ForEach(Array(model.people.enumerated()), id: \.element.id) { index, person in
                        if index > 0 { GuestStyle.divider }
                        personRow(person)
                    }
                }
                .transition(AppMotion.opacityTransition)
            }
        }
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: model.loaded)
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: model.people.map(\.id))
    }

    /// One person on one machine: what they hold there, on which devices, and when they were
    /// last seen. Everything else (Share Gram, removing an agent, a device or the person) is
    /// on their page.
    private func personRow(_ item: GuestAccessModel.Person) -> some View {
        let person = item.person
        let state = GuestPresence(lastSeenMs: person.lastSeenMs)
        return NavigationLink(value: GuestPersonRoute(id: item.id)) {
            HStack(alignment: .center, spacing: 12) {
                GuestInitialTile(name: person.name, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(person.name).font(Typography.app(16, .semibold)).foregroundStyle(Palette.text)
                    Text(GuestPeopleText.agents(person, on: item.machine))
                        .font(Typography.app(13)).foregroundStyle(Palette.textDim).lineLimit(2)
                    Text(GuestPeopleText.devices(person))
                        .font(Typography.app(13)).foregroundStyle(Palette.textDim).lineLimit(2)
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

    // MARK: Invites

    private var invitesCard: some View {
        GuestStyle.card {
            ForEach(Array(model.invites.enumerated()), id: \.element.id) { index, item in
                if index > 0 { GuestStyle.divider }
                HStack(spacing: 12) {
                    if item.invite.grant?.isFolder == true {
                        Image(systemName: "folder")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Palette.textDim)
                            .frame(width: 24)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.invite.name).font(Typography.app(16, .semibold)).foregroundStyle(Palette.text)
                        Text(inviteDetail(item))
                            .font(Typography.app(13)).foregroundStyle(Palette.textFaint).lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    Button("Cancel") {
                        Task { await revoke(.invite(item.invite.inviteID), on: item.machine) }
                    }
                    .buttonStyle(.capsule(.secondary))
                    .accessibilityLabel("Cancel invite for \(item.invite.name)")
                    .accessibilityIdentifier("guest-cancel-\(item.invite.name)")
                }
                .padding(.horizontal, 16).padding(.vertical, 14)
            }
        }
    }

    private func inviteDetail(_ item: GuestAccessModel.Invite) -> String {
        let target: String
        if let grant = item.invite.grant, grant.isFolder {
            let state: String
            if grant.folderDeleted {
                state = " · Folder deleted"
            } else if let members = grant.folderMembers {
                state = members.isEmpty ? " · Empty folder"
                    : " · \(members.count) \(members.count == 1 ? "agent" : "agents")"
            } else {
                state = ""
            }
            target = "Folder \(grant.displayTitle)\(state)"
        } else {
            target = item.invite.grant?.agentName ?? "An agent"
        }
        var text = "\(target) on \(item.machine.label)" + (item.invite.shareGram ? " · Gram shared" : "")
        if let expires = item.invite.expiresMs {
            let remaining = Double(expires) / 1000 - Date().timeIntervalSince1970
            text += " · " + GuestPresence.remaining(remaining)
        }
        return text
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
            Text("Shown on new invites as “Shared by \(GuestOwnerName.normalized(ownerName) ?? "you")”.")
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

    private func revoke(_ target: GuestRevokeTarget, on machine: GuestMachine) async {
        do {
            try await client.guestRevoke(target, machine: machine.alias)
        } catch {
            actionError = GuestAdminError.message(error)
        }
        await reload()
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

/// Plain-language presence and times for the Shared access screen.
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
        case .neverConnected: return "accepted · not connected yet"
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

    /// "25 Nov": the day a share began or a device was added.
    static func day(_ ms: UInt64) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d MMM"
        return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    static func remaining(_ seconds: Double) -> String {
        let s = Int(max(0, seconds))
        if s < 3600 { return "expires in \(max(1, s / 60)) min" }
        return "expires in \(s / 3600) h"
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
