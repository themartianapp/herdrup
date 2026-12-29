import Foundation
import UIKit
import HerdrKit

/// One machine in SHARED WITH YOU: the grants on it this device holds, and the ones the
/// HerdrUp account holds that this device hasn't opened yet (`synced`, #700). One row per
/// machine, however many agents.
struct SharedMachineGroup: Identifiable {
    struct Identity: Hashable {
        let hostID: String
        let publicKey: Data

        init(_ endpoint: RelayEndpoint) {
            hostID = endpoint.hostID
            publicKey = endpoint.hostPublicKey
        }

        init(_ access: GuestAccess) { self.init(access.endpoint) }
    }
    let id: Identity
    var accesses: [GuestAccess]
    var synced: [AccountShare] = []

    var machineLabel: String { accesses.first?.machineLabel ?? synced.first?.machineLabel ?? "" }
    var ownerName: String { accesses.first?.ownerName ?? synced.first?.ownerName ?? "" }
    var agentNames: [String] {
        accesses.map { $0.isFolder ? "Folder \($0.displayTitle)" : $0.agentName }
            + synced.map { $0.isFolder ? "Folder \($0.displayTitle)" : $0.displayTitle }
    }
}

/// Machines someone else shared with this phone ("Shared with you"). Each entry is a
/// grant for one agent on one machine; it holds no secret (the device key lives in
/// the Keychain), so the list is plain JSON in UserDefaults.
///
/// Shares added to the HerdrUp account (#700) also live in the account's `shares`
/// collection: `HerdrUpAccount` watches `machines` and syncs (`AccountShareSync` pushes or
/// deletes them), `ledger` keeps which account each one belongs to and the leaves not yet
/// written to it (across sign-outs), and the account's shares this device hasn't opened are
/// listed as `accountShares` until they are.
@MainActor
final class SharedMachinesStore: ObservableObject {
    static let shared: SharedMachinesStore = {
        #if DEBUG
        // Screenshot mocks and UI tests never read or write the real list; the guest
        // home mocks start with their mock shares, which Leave then removes.
        if let mode = ScreenshotMock.mode {
            return SharedMachinesStore(defaults: nil, machines: SharedMachinesStore.mockShares(mode), firstOpen: GuestMockTransport.firstOpen)
        }
        #endif
        return SharedMachinesStore(defaults: ShareStorage.defaults)
    }()

    static let defaultsKey = ShareStorage.guestsKey
    static let ledgerKey = "guest.accountLedger.v1"

    /// Nil keeps the list in memory only (screenshot mocks and UI tests).
    private let defaults: UserDefaults?
    /// Opens an account share on this device for the first time; the relay unless a mock
    /// stands in.
    private let firstOpen: @MainActor (AccountShare) async throws -> GuestAccess

    @Published private(set) var machines: [GuestAccess]
    /// The HerdrUp account's shares that this device hasn't opened (set by each sync;
    /// empty when signed out).
    @Published private(set) var accountShares: [AccountShare] = []
    /// Which account each account-bound share belongs to, and the leaves not yet written to
    /// it. Kept with the shares: a sign-out doesn't clear it.
    var ledger: AccountShareLedger {
        didSet {
            guard ledger != oldValue, let defaults, let data = try? JSONEncoder().encode(ledger) else { return }
            defaults.set(data, forKey: Self.ledgerKey)
        }
    }

    /// Nothing shared with this device, here or through the account.
    var isEmpty: Bool { machines.isEmpty && accountShares.isEmpty }

    /// Display names are not identity: two hosts can use the same label.
    var groups: [SharedMachineGroup] {
        var groups: [SharedMachineGroup] = []
        var indexes: [SharedMachineGroup.Identity: Int] = [:]
        for access in machines {
            let identity = SharedMachineGroup.Identity(access)
            if let index = indexes[identity] {
                groups[index].accesses.append(access)
            } else {
                indexes[identity] = groups.count
                groups.append(SharedMachineGroup(id: identity, accesses: [access]))
            }
        }
        for share in accountShares {
            let identity = SharedMachineGroup.Identity(share.endpoint)
            if let index = indexes[identity] {
                groups[index].synced.append(share)
            } else {
                indexes[identity] = groups.count
                groups.append(SharedMachineGroup(id: identity, accesses: [], synced: [share]))
            }
        }
        return groups
    }

    init(defaults: UserDefaults?, machines: [GuestAccess] = [],
         firstOpen: @escaping @MainActor (AccountShare) async throws -> GuestAccess = SharedMachinesStore.openOverRelay) {
        self.defaults = defaults
        self.firstOpen = firstOpen
        if let data = defaults?.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([GuestAccess].self, from: data) {
            self.machines = decoded
        } else {
            self.machines = machines
        }
        ledger = defaults?.data(forKey: Self.ledgerKey)
            .flatMap { try? JSONDecoder().decode(AccountShareLedger.self, from: $0) } ?? AccountShareLedger()
    }

    /// A first open over the relay: the account's statement for this device and the share's
    /// `guest_id`, no invite.
    static func openOverRelay(_ share: AccountShare) async throws -> GuestAccess {
        try await GuestSession.open(share, identity: try GuestDevice.identity(), device: UIDevice.current.model,
                                    statements: AccountGuestStatements())
    }

    /// Adds a grant, replacing any earlier one with the same id (accepting a fresh
    /// invite from the same host as the same guest refreshes it in place).
    func add(_ access: GuestAccess) {
        if let index = machines.firstIndex(where: { $0.id == access.id }) {
            machines[index] = access
        } else {
            machines.append(access)
        }
        accountShares.removeAll { $0.id == access.id }
        persist()
    }

    /// What opening a machine from SHARED WITH YOU gave: the grant its home starts from (nil
    /// when nothing on it could be opened), and the account's shares that couldn't be.
    struct Opened {
        var access: GuestAccess?
        var failures: [(share: AccountShare, error: Error)] = []
    }

    /// Opens one unopened account share on this device (a returning hello with the account's
    /// statement, nothing to accept) and saves the resulting grant.
    func open(_ share: AccountShare) async throws {
        let access = try await firstOpen(share)
        add(access)
    }

    /// Opens a machine from SHARED WITH YOU. The account's shares on it that this device
    /// hasn't opened are opened first, with nothing to accept; one that couldn't be stays
    /// listed and is reported.
    func open(_ group: SharedMachineGroup) async -> Opened {
        var opened = Opened()
        for share in group.synced {
            do {
                try await open(share)
            } catch {
                opened.failures.append((share, error))
            }
        }
        opened.access = machines.first { SharedMachineGroup.Identity($0) == group.id }
        return opened
    }

    /// The live share with `id`, or nil if this phone no longer holds it.
    func access(id: GuestAccess.ID) -> GuestAccess? {
        machines.first { $0.id == id }
    }

    /// Saves what the host reports about a grant now (the owner renamed its agent). A grant
    /// this phone already left stays gone.
    func update(_ access: GuestAccess) {
        guard let index = machines.firstIndex(where: { $0.id == access.id }),
              machines[index] != access else { return }
        machines[index] = access
        persist()
    }

    /// Updates a live share's bound agent target (and name, if reported) from a returning
    /// guest handshake. A grant this phone already left stays gone (never resurrected).
    @discardableResult
    func rebind(id: GuestAccess.ID, to binding: GuestAgentBinding) -> GuestAccess? {
        guard let updated = GuestAccess.applyRebind(binding, forID: id, in: &machines) else { return nil }
        persist()
        return updated
    }

    /// Updates a live folder share's name and deleted flag from `agent.list` or `hello`.
    /// A grant this phone already left stays gone (never resurrected).
    @discardableResult
    func updateFolder(id: GuestAccess.ID, folder: GuestFolderInfo) -> GuestAccess? {
        guard let index = machines.firstIndex(where: { $0.id == id }),
              let updated = machines[index].withFolder(folder) else { return nil }
        machines[index] = updated
        persist()
        return updated
    }

    /// Removes a grant; its host stops pushing to this phone for it, and nothing it showed
    /// stays on this phone. One in the account is left there too (the ledger keeps the leave
    /// until its account deletes it), so it leaves every device.
    func remove(_ access: GuestAccess) {
        ledger.left(access)
        drop([access])
    }

    /// Removes grants left on another device of the account: nothing more to tell it.
    func removeLeftElsewhere(_ ids: Set<String>) {
        drop(machines.filter { ids.contains($0.id) })
    }

    func setAccountShares(_ shares: [AccountShare]) {
        if accountShares != shares { accountShares = shares }
    }

    private func drop(_ accesses: [GuestAccess]) {
        guard !accesses.isEmpty else { return }
        for access in accesses {
            GuestPushCenter.shared.leaving(access)
            AppContentCache.wipe(share: access)
            UserDefaults.standard.removeObject(forKey: GuestHomeView.folderOpenKey(access.id))
            SidePanelMemory.removeGuestMachine(accessID: access.id)
        }
        let ids = Set(accesses.map(\.id))
        machines.removeAll { ids.contains($0.id) }
        persist()
    }

    private func persist() {
        guard let defaults, let data = try? JSONEncoder().encode(machines) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// An invite waiting on the Accept screen. Identifiable so a second link opened while
/// one is showing replaces it rather than being ignored.
struct PendingGuestInvite: Identifiable {
    let id = UUID()
    let invite: GuestInvite
}

/// Where every invite enters the app (a tapped link, a paste, a scan). RootView
/// presents whatever lands here.
@MainActor
final class GuestInviteRouter: ObservableObject {
    static let shared = GuestInviteRouter()

    @Published var pending: PendingGuestInvite?
    /// Why the last link could not be read, shown as an alert.
    @Published var failure: String?
    /// The link to try again from that alert, when it failed only for want of the network.
    @Published private(set) var retryText: String?
    private var resolving: Task<Void, Never>?

    /// Whether `RootView` currently presents an invite cover or failure alert from this router.
    var isPresentingCover: Bool {
        pending != nil || failure != nil
    }

    /// Reads `text` as an invite (fetching a short link's sealed invite from its relay) and
    /// presents it, or records why it isn't one. A newer link replaces one still resolving.
    func open(_ text: String) {
        resolving?.cancel()
        failure = nil
        retryText = nil
        resolving = Task { [weak self] in
            do {
                let invite = try await GuestInvite.resolve(text)
                guard !Task.isCancelled else { return }
                self?.pending = PendingGuestInvite(invite: invite)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.retryText = (error as? GuestInvite.Failure) == .unreachable ? text : nil
                self.failure = GuestDevice.describe(error, machine: "")
            }
        }
    }

    /// Opens the link whose fetch failed again.
    func retry() {
        guard let text = retryText else { return }
        open(text)
    }

    /// Whether a URL is an invite link in any form.
    static func isInviteLink(_ url: URL) -> Bool {
        GuestInvite.isInviteLink(url.absoluteString)
    }
}

#if DEBUG
extension SharedMachinesStore {
    /// The shares a guest home mock starts with, for this configuration (`HERDR_MOCK_GUEST_FOLDER`),
    /// with their folder shares closed.
    static func mockShares(_ mode: ScreenshotMock) -> [GuestAccess] {
        let seeded: [GuestAccess] = switch mode {
        case .guest: [GuestMockTransport.homeAccess]
        case .guestMachine: GuestMockTransport.machineAccesses
        default: []
        }
        for access in seeded {
            UserDefaults.standard.removeObject(forKey: GuestHomeView.folderOpenKey(access.id))
        }
        return seeded
    }

    /// UITestReset: the list a fresh mock launch starts with. `shared` is made once per
    /// process, so without this a reused app keeps the last test's shares (one it left, or
    /// the folder share of another configuration).
    func resetForUITest() {
        guard let mode = ScreenshotMock.mode else { return }
        machines = Self.mockShares(mode)
        accountShares = []
        ledger = AccountShareLedger()
    }
}

extension GuestInviteRouter {
    /// UITestReset: no invite showing or resolving, as at launch.
    func resetForUITest() {
        resolving?.cancel()
        resolving = nil
        pending = nil
        failure = nil
        retryText = nil
    }
}
#endif
