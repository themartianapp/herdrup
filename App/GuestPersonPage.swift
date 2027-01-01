import HerdrKit
import SwiftUI

// Settings → Shared → a person (design 4B, owner pick 2026-11-16; frames o2 and o3 of the
// account-shares mockup): what they can use in the browser and in AI apps, on every machine,
// their devices, and removing one of those or stopping everything.

/// The value a PEOPLE row pushes: the person's name, `Sharer.id`.
struct GuestPersonRoute: Hashable {
    let name: String
}

/// A person's initial on the neutral tile the Shared rows use.
struct GuestInitialTile: View {
    let name: String
    let size: CGFloat

    var body: some View {
        Text(String(name.prefix(1)).uppercased())
            .font(Typography.app((size * 0.44).rounded(), .bold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: (size / 4).rounded()).fill(GuestStyle.avatar))
            .accessibilityHidden(true)
    }
}

/// How a person reads in the PEOPLE row and on their page.
enum GuestPeopleText {
    /// Label for one grant: the agent name, or "folder <name>" for a folder grant.
    static func grantLabel(_ grant: GuestRecord) -> String {
        if let g = grant.grant, g.isFolder {
            return "folder \(g.displayTitle)"
        }
        return grant.grant?.agentName ?? "an agent"
    }

    /// Each shared target once, in the order the person got them.
    static func agentNames(_ person: GuestPerson) -> [String] {
        var names: [String] = []
        for grant in person.grants {
            let name = grantLabel(grant)
            if !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// "enyo, orgstudio on hetzner".
    static func agents(_ person: GuestPerson, on machine: GuestMachine) -> String {
        "\(agentNames(person).joined(separator: ", ")) on \(machine.label)"
    }

    /// What a link nobody opened gives: "llm-opt on hetzner · Gram shared".
    static func link(_ link: UnopenedLink) -> String {
        guard let item = link.invite else { return link.app?.detail ?? "" }
        var target = item.invite.grant?.agentName ?? "An agent"
        if let grant = item.invite.grant, grant.isFolder {
            target = "Folder \(grant.displayTitle)"
            if grant.folderDeleted {
                target += " · Folder deleted"
            } else if let members = grant.folderMembers {
                target += members.isEmpty ? " · Empty folder" : " · \(count(members.count, "agent"))"
            }
        }
        return "\(target) on \(item.machine.label)" + (item.invite.shareGram ? " · Gram shared" : "")
    }

    /// "HerdrUp account · iPhone, MacBook" or, for a plain share, "Only this device · iPhone".
    static func devices(_ person: GuestPerson) -> String {
        let names = person.devices.map(deviceName)
        if person.accountBound {
            return names.isEmpty ? "HerdrUp account" : "HerdrUp account · " + names.joined(separator: ", ")
        }
        return (["Only this device"] + names.prefix(1)).joined(separator: " · ")
    }

    static func deviceName(_ device: GuestDeviceInfo) -> String {
        device.device ?? "Unnamed device"
    }

    static func count(_ n: Int, _ noun: String) -> String {
        "\(n) \(noun)\(n == 1 ? "" : "s")"
    }
}

/// One person's page. It reads the person live from the model, so a removal shows as soon as
/// the reload lands, and it closes itself once they have no access left. A failed reload keeps
/// them (marked stale by the model), so the page and the action's error stay.
struct GuestPersonPage: View {
    let client: HerdrClient
    @ObservedObject var model: GuestAccessModel
    let name: String
    let reload: () async -> Void

    private enum Confirmation {
        case grant(GuestRecord, SharedChat)
        case app(SharedLink)
    }

    /// One device of one machine's chats: herdr keeps the devices per machine.
    private struct Device {
        let info: GuestDeviceInfo
        let chat: SharedChat
    }

    @Environment(\.dismiss) private var dismiss
    /// The person as last loaded, so the page keeps its content while it closes after a
    /// removal instead of going blank under the pop.
    @State private var shown: Sharer?
    /// The agents each AI app can use now, by its id: the owner can change them under AI apps.
    @State private var appAgents: [String: [String]] = [:]
    /// What the Stop sheet lists, held apart so that a reload doesn't change it meanwhile.
    @State private var stopping: Sharer?
    @State private var confirming: Confirmation?
    /// The device the person's menu asked to remove, confirmed before it goes.
    @State private var deviceCandidate: Device?
    @State private var working = false
    @State private var actionError: String?

    /// The person as last loaded.
    private var current: Sharer? { model.sharer(name: name) ?? shown }

    private func withLiveAgents(_ app: SharedLink) -> SharedLink {
        guard let names = appAgents[app.id], !names.isEmpty else { return app }
        var app = app
        app.agents = names
        return app
    }

    var body: some View {
        let item = current
        ZStack {
            Palette.ground.ignoresSafeArea()
            VStack(spacing: 0) {
                SectionTopBar(title: name, leading: {
                    SectionBackSlot(.leading) { backButton }
                }) {
                    SectionBackSlot(.trailing) { backButton }
                }
                ScrollView {
                    if let item { content(item) }
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .alert(confirming.map { "\(action($0))?" } ?? "",
               isPresented: $confirming.isPresent(), presenting: confirming) { confirm in
            Button(action(confirm), role: .destructive) {
                Task { await perform(confirm) }
            }
            .accessibilityIdentifier("guest-confirm-remove")
            Button("Cancel", role: .cancel) {}
        } message: { confirm in
            Text(message(confirm))
        }
        .confirmationDialog("Remove \(deviceCandidate.map { GuestPeopleText.deviceName($0.info) } ?? "device")?",
                            isPresented: $deviceCandidate.isPresent(), titleVisibility: .visible,
                            presenting: deviceCandidate) { device in
            Button("Remove device", role: .destructive) {
                Task { await removeDevice(device) }
            }
            .accessibilityIdentifier("guest-confirm-remove-device")
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It can no longer open the agents shared with \(name).")
        }
        .alert("Shared", isPresented: $actionError.isPresent()) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
        // Reloads once the sheet is gone: the page may close with what it shows, and a page
        // that closes under its own sheet takes the sheet's errors with it.
        .sheet(item: $stopping, onDismiss: {
            Task {
                await reload()
                working = false
            }
        }) { person in
            GuestStopSheet(client: client, model: model, opened: person)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Palette.ground)
                .presentationCornerRadius(30)
        }
        .task {
            // The list's own load ends with the list, which this page covers on iPhone.
            if !model.allLoaded { await reload() }
        }
        .task(id: model.revision) {
            guard let live = model.sharer(name: name), live.hasAccess else {
                if model.allLoaded, shown != nil, stopping == nil { dismiss() }
                return
            }
            shown = live
            for app in live.apps {
                if let names = await McpConnectRouter.shared.shares.agentNames(of: app), !Task.isCancelled {
                    appAgents[app.id] = names
                }
            }
        }
    }

    private var backButton: some View {
        SectionBarButton(icon: "chevron.left", label: "Back", identifier: "guest-person-back") { dismiss() }
    }

    private func content(_ person: Sharer) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            header(person)
            ForEach(person.chats.filter(\.stale)) { chat in
                warning(staleNote(chat))
                    .accessibilityIdentifier("guest-person-stale")
            }
            if let error = model.linksError {
                warning("Couldn't load who uses AI apps: \(error)")
            } else if let note = model.linksNote {
                warning(note)
            }
            ForEach(model.failures.filter { failure in
                !person.chats.contains { $0.stale && $0.machine == failure.machine }
            }) { failure in
                warning(failure.text)
            }
            if !person.chats.isEmpty { chatSection(person) }
            if !person.apps.isEmpty { appSection(person) }
            if !person.unopened.isEmpty { linkSection(person) }
            if !person.chats.isEmpty { deviceSection(person) }
            Button("Stop sharing") {
                var person = person
                person.updateApps(withLiveAgents)
                // Until the reload after the sheet lands, the page shows what may be gone.
                working = true
                stopping = person
            }
            .buttonStyle(.capsule(.secondary, .large, fullWidth: true))
            .disabled(working || !model.allLoaded)
            .padding(.horizontal, 16).padding(.top, 24)
            .accessibilityIdentifier("guest-person-remove")
            Text("Ends everything you share with \(person.name).")
                .font(Typography.app(13)).foregroundStyle(Palette.textFaint)
                .multilineTextAlignment(.center).frame(maxWidth: .infinity)
                .padding(.horizontal, 24).padding(.top, 10)
        }
        .padding(.bottom, 24)
    }

    @ViewBuilder private func chatSection(_ person: Sharer) -> some View {
        let grants = person.chats.flatMap { chat in chat.person.grants.map { (grant: $0, chat: chat) } }
        GuestStyle.sectionLabel("CHAT", top: 22)
        GuestStyle.card {
            ForEach(Array(grants.enumerated()), id: \.offset) { index, item in
                if index > 0 { GuestStyle.divider }
                agentRow(item.grant, item: item.chat)
            }
        }
    }

    @ViewBuilder private func appSection(_ person: Sharer) -> some View {
        GuestStyle.sectionLabel("AI APPS", top: 22)
        GuestStyle.card {
            ForEach(Array(person.apps.enumerated()), id: \.element.id) { index, app in
                if index > 0 { GuestStyle.divider }
                appRow(withLiveAgents(app))
            }
        }
    }

    @ViewBuilder private func linkSection(_ person: Sharer) -> some View {
        GuestStyle.sectionLabel("LINKS", top: 22)
        GuestStyle.card {
            ForEach(Array(person.unopened.enumerated()), id: \.element.id) { index, link in
                if index > 0 { GuestStyle.divider }
                GuestLinkRow(link: link, title: nil, busy: working, enabled: model.allLoaded) {
                    Task { await stop(ShareEnding.of(link, missed: model.missed)) }
                }
                .padding(.horizontal, DesignTokens.Space.screenInset).padding(.vertical, 14)
            }
        }
    }

    @ViewBuilder private func deviceSection(_ person: Sharer) -> some View {
        let devices = person.chats.flatMap { chat in chat.person.devices.map { Device(info: $0, chat: chat) } }
        GuestStyle.sectionLabel("DEVICES")
        GuestStyle.card {
            if devices.isEmpty {
                Text("No device can open these shares now.")
                    .font(Typography.app(14)).foregroundStyle(Palette.textFaint)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 14)
            }
            ForEach(Array(devices.enumerated()), id: \.offset) { index, device in
                if index > 0 { GuestStyle.divider }
                deviceRow(device, namingMachine: person.chats.count > 1)
            }
        }
        if person.chats.contains(where: { !$0.person.accountBound }) {
            footnote("Single device only; others need a new link.")
        }
    }

    private func warning(_ text: String) -> some View {
        Text(text)
            .font(Typography.app(12.5)).foregroundStyle(Palette.waiting)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 18).padding(.top, 12)
    }

    /// The page stays on a failed reload, so it says the content may be out of date and why.
    private func staleNote(_ item: SharedChat) -> String {
        let reason = model.failure(on: item.machine).map { ": \($0.message)" } ?? ""
        return "Couldn't reload \(item.machine.label)\(reason). This may be out of date."
    }

    // MARK: Header

    private func header(_ person: Sharer) -> some View {
        let state = GuestPresence(lastSeenMs: person.lastUsedMs)
        // Name a device only when its own last use is the person's latest, within herdr's
        // one-minute stamping: the share's own time says some device, not which.
        let device = person.chats.compactMap(\.person.lastSeenDevice)
            .max { ($0.lastSeenMs ?? 0) < ($1.lastSeenMs ?? 0) }
            .flatMap { seen -> String? in
                guard let own = seen.lastSeenMs, let latest = person.lastUsedMs, own + 60_000 >= latest else { return nil }
                return seen.device
            }
        return VStack(spacing: 6) {
            GuestInitialTile(name: person.name, size: 72)
            Text(person.name).font(Typography.app(24, .bold)).foregroundStyle(Palette.text)
                .padding(.top, 8)
            HStack(spacing: 6) {
                Circle().fill(state.color).frame(width: 8, height: 8)
                Text(state.headline(on: device))
            }
            if let account = accountLine(person) { Text(account) }
            if !person.apps.isEmpty { Text(person.ways) }
        }
        .font(Typography.app(14)).foregroundStyle(Palette.textDim)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16).padding(.top, 12)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("guest-person-header")
    }

    /// "HerdrUp account · 3 devices", or the one device of a plain share.
    private func accountLine(_ person: Sharer) -> String? {
        guard let first = person.chats.first?.person else { return nil }
        guard person.chats.contains(where: \.person.accountBound) else {
            return person.chats.count == 1 ? GuestPeopleText.devices(first) : nil
        }
        let devices = Set(person.chats.flatMap(\.person.devices).map(\.fingerprint))
        return "HerdrUp account · " + GuestPeopleText.count(devices.count, "device")
    }

    // MARK: Agents

    private func agentRow(_ grant: GuestRecord, item: SharedChat) -> some View {
        let isFolder = grant.grant?.isFolder == true
        let title = grant.grant?.displayTitle ?? (isFolder ? "Folder" : "An agent")
        var detailParts: [String] = []
        if isFolder {
            if grant.grant?.folderDeleted == true {
                detailParts.append("Folder deleted")
            } else if let members = grant.grant?.folderMembers {
                if members.isEmpty {
                    detailParts.append("Empty folder")
                } else {
                    let preview = members.prefix(3).joined(separator: ", ")
                    let extra = members.count > 3 ? " +\(members.count - 3)" : ""
                    detailParts.append("\(GuestPeopleText.count(members.count, "agent")): \(preview)\(extra)")
                }
            } else {
                detailParts.append("Folder")
            }
        }
        detailParts.append("on \(item.machine.label)")
        if let created = grant.createdMs { detailParts.append("since \(GuestPresence.day(created))") }
        if sharesGram(grant, on: item.machine) { detailParts.append("Gram shared") }
        let detail = detailParts.joined(separator: " · ")
        let gramDescription = isFolder
            ? "\(item.person.name) sees what agents in \(title) send you, and is notified"
            : "\(item.person.name) sees what \(title) sends you, and is notified"
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                if isFolder {
                    Image(systemName: "folder")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Palette.textDim)
                        .frame(width: 30, height: 30)
                        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.tile).fill(Palette.surfaceRaised))
                        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.tile).stroke(Palette.hairline, lineWidth: 1))
                        .accessibilityHidden(true)
                } else {
                    GramAvatar(name: title, size: 30)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Typography.app(16, .semibold)).foregroundStyle(Palette.text)
                    Text(detail).font(Typography.app(13)).foregroundStyle(Palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("guest-agent-\(title)")
                Button("Remove") { confirming = .grant(grant, item) }
                    .buttonStyle(.capsule(.secondary, .compact))
                    .disabled(working)
                    .accessibilityLabel("Remove \(isFolder ? "folder \(title)" : title)")
                    .accessibilityIdentifier("guest-agent-remove-\(title)")
            }
            Toggle(isOn: Binding(
                get: { sharesGram(grant, on: item.machine) },
                set: { on in Task { await setShareGram(on, for: grant, on: item.machine) } }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Share Gram").font(Typography.app(14, .semibold)).foregroundStyle(Palette.text)
                    Text(gramDescription)
                        .font(Typography.app(12)).foregroundStyle(Palette.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.herdrSwitch)
            .padding(.leading, 42)
            .accessibilityIdentifier("guest-share-gram-\(title)")
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    private func sharesGram(_ grant: GuestRecord, on machine: GuestMachine) -> Bool {
        model.shareGramPending[GuestAccessModel.shareKey(grant, on: machine)] ?? grant.shareGram
    }

    /// `guest.update` for one share, on the machine that holds it. Flips made while one is in
    /// flight are sent after it, as the latest choice only, so the daemon ends on the owner's
    /// last choice; the run that sends them reloads and reports once, at the end.
    private func setShareGram(_ on: Bool, for grant: GuestRecord, on machine: GuestMachine) async {
        let key = GuestAccessModel.shareKey(grant, on: machine)
        model.shareGramPending[key] = on
        var failure: String?
        let outcome = await model.shareGramSender.submit(on, for: key) { value in
            do {
                try await client.guestUpdate(guestID: grant.guestID, shareGram: value, machine: machine.alias)
                failure = nil
            } catch let api as APIError where api.isUnknownMethod {
                failure = "Update Herdr on \(machine.label) to share Gram."
                throw api
            } catch {
                failure = GuestAdminError.message(error)
                throw error
            }
        }
        guard case .finished(let failed) = outcome else { return }
        await reload()
        model.shareGramPending[key] = nil
        if failed, let failure { actionError = failure }
    }

    // MARK: AI apps

    private func appRow(_ app: SharedLink) -> some View {
        var lines = [app.detail]
        lines.append(app.recorded ? "Sign in to the HerdrUp account you shared it with to see if it is used."
                     : app.lastUsedMs > 0
                     ? GuestPresence(lastSeenMs: UInt64(app.lastUsedMs)).text : "not used yet")
        if !app.known { lines.append("May be your own app: it only has the name \(name).") }
        return HStack(alignment: .center, spacing: DesignTokens.Space.stackLarge) {
            Image(systemName: "sparkles")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Palette.textDim)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.tile).fill(Palette.surfaceRaised))
                .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.tile).stroke(Palette.hairline, lineWidth: 1))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text(app.appName).font(Typography.app(16, .semibold)).foregroundStyle(Palette.text)
                ForEach(lines, id: \.self) { line in
                    Text(line).font(Typography.app(13)).foregroundStyle(Palette.textDim)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("guest-app-\(app.clientName)")
            Button("Remove") { confirming = .app(app) }
                .buttonStyle(.capsule(.secondary, .compact))
                .disabled(working)
                .accessibilityLabel("Remove \(app.appName)")
                .accessibilityIdentifier("guest-app-remove-\(app.clientName)")
        }
        .padding(.horizontal, DesignTokens.Space.screenInset).padding(.vertical, 14)
    }

    // MARK: Devices

    private func deviceRow(_ item: Device, namingMachine: Bool) -> some View {
        let device = item.info
        let name = GuestPeopleText.deviceName(device)
        var status: [String] = namingMachine ? ["on \(item.chat.machine.label)"] : []
        if let seen = device.lastSeenMs { status.append(GuestPresence(lastSeenMs: seen).deviceText) }
        if let added = device.addedMs { status.append("added \(GuestPresence.day(added))") }
        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: Self.icon(for: name))
                .font(.system(size: 16)).foregroundStyle(Palette.textDim)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(Typography.app(16)).foregroundStyle(Palette.text)
                HStack(spacing: 6) {
                    if let seen = device.lastSeenMs {
                        Circle().fill(GuestPresence(lastSeenMs: seen).color).frame(width: 7, height: 7)
                    }
                    Text(status.joined(separator: " · "))
                }
                .font(Typography.machine(12)).foregroundStyle(Palette.textFaint)
                // The key ties the device to its activity-log lines.
                Text(device.fingerprint)
                    .font(Typography.machine(11.5)).foregroundStyle(Palette.textFaint)
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("guest-device-\(name)")
            // A plain share is one device: removing it is removing the person, below.
            if item.chat.person.accountBound {
                Menu {
                    Button(role: .destructive) {
                        deviceCandidate = item
                    } label: {
                        Label("Remove device", systemImage: "minus.circle")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.button)
                .buttonStyle(.circle())
                .disabled(working)
                .accessibilityLabel("\(name) actions")
                .accessibilityIdentifier("guest-device-menu-\(name)")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    /// The device's kind from the name it gave herdr ("iPhone", "MacBook", "Browser (…)").
    private static func icon(for name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("iphone") { return "iphone" }
        if lower.contains("ipad") { return "ipad" }
        if lower.contains("browser") || lower.contains("chrome") || lower.contains("safari") { return "globe" }
        if lower.contains("macbook") { return "laptopcomputer" }
        return "desktopcomputer"
    }

    /// herdr keeps each share's devices separately, so a device goes from every share of the
    /// person that it may use.
    private func removeDevice(_ candidate: Device) async {
        let (device, item) = (candidate.info, candidate.chat)
        working = true
        for grant in item.person.grantsHolding(fingerprint: device.fingerprint) {
            do {
                try await client.guestRemoveDevice(guestID: grant.guestID, fingerprint: device.fingerprint,
                                                   machine: item.machine.alias)
            } catch let api as APIError where api.isUnknownMethod {
                actionError = "Update Herdr on \(item.machine.label) to remove a device."
                break
            } catch {
                actionError = GuestAdminError.message(error)
                break
            }
        }
        await reload()
        working = false
    }

    // MARK: Removing one agent or AI app

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(Typography.app(12.5)).foregroundStyle(Palette.textFaint)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 18).padding(.top, 8)
    }

    private func action(_ confirm: Confirmation) -> String {
        switch confirm {
        case .app(let app): return "Remove \(app.appName)"
        case .grant(let grant, _):
            if let g = grant.grant, g.isFolder { return "Remove folder \(g.displayTitle)" }
            return "Remove \(grant.grant?.agentName ?? "this agent")"
        }
    }

    /// Names what goes: the agents/folders, the machine, and every device that loses them. One
    /// share may reach fewer devices than the person has, so it names its own.
    private func message(_ confirm: Confirmation) -> String {
        switch confirm {
        case .app(let app):
            return "\(name) can no longer use \(app.detail) from this AI app."
        case .grant(let grant, let chat):
            let devices = grant.usableDevices.map(GuestPeopleText.deviceName)
            let reach = devices.count > 1
                ? "on all \(devices.count) devices (\(devices.joined(separator: ", ")))"
                : "on their \(devices.first ?? "device")"
            return "\(name) loses \(GuestPeopleText.grantLabel(grant)) on \(chat.machine.label) \(reach) "
                + "right away, and open sessions close."
        }
    }

    private func perform(_ confirm: Confirmation) async {
        switch confirm {
        case .app(let app): await stop([.of(app)])
        case .grant(let grant, let chat):
            working = true
            do {
                try await client.guestRevoke(.guest(grant.guestID), machine: chat.machine.alias)
            } catch {
                actionError = GuestAdminError.message(error)
            }
            await reload()
            working = false
        }
    }

    private func stop(_ endings: [ShareEnding]) async {
        working = true
        let failures = await model.stop(endings, client: client)
        if !failures.isEmpty { actionError = failures.joined(separator: "\n") }
        await reload()
        working = false
    }
}
