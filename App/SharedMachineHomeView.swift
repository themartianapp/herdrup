import SwiftUI
import HerdrKit

/// One machine home, with each grant retaining its own authenticated connection,
/// pane, Gram permissions, push routing, and leave action. It holds the guest's one Gram
/// inbox (#697) across every share on the phone, the Gram tab's.
struct SharedMachineHomeView: View {
    let access: GuestAccess
    /// Opens a grant's connection; the relay unless a mock stands in.
    let connect: (GuestAccess) throws -> GuestConnection
    let onBack: (() -> Void)?
    /// Settings › Connect your own machine (see `GuestHomeView.onConnectOwnMachine`).
    let onConnectOwnMachine: (() -> Void)?
    let onLeave: () -> Void
    @ObservedObject private var store = SharedMachinesStore.shared
    @StateObject private var inbox: GuestGramInbox
    @State private var settingsAccess: GuestAccess?
    @State private var settingsConnection: GuestConnection?
    /// What each grant's row last read, so the Settings list tells apart agents that share
    /// a name.
    @State private var statuses = GuestShareStatusBoard()
    @State private var tab: GuestHomeView.Tab = .agents

    init(access: GuestAccess, connect: @escaping (GuestAccess) throws -> GuestConnection = GuestConnection.open,
         onBack: (() -> Void)?, onConnectOwnMachine: (() -> Void)? = nil,
         onLeave: @escaping () -> Void) {
        self.access = access
        self.connect = connect
        self.onBack = onBack
        self.onConnectOwnMachine = onConnectOwnMachine
        self.onLeave = onLeave
        _inbox = StateObject(wrappedValue: GuestGramInbox(connect: connect))
    }

    private var peers: [GuestAccess] {
        store.groups.first { $0.id == SharedMachineGroup.Identity(access) }?.accesses ?? [access]
    }

    var body: some View {
        shell
            .onChange(of: store.machines, initial: true) { _, machines in inbox.sync(machines) }
            // Shares on other machines have no Agents screen polling them: ask those without
            // Gram again now and then, so an owner turning it on (or a host back online) shows.
            .task { await inbox.rediscover() }
            #if DEBUG
            .overlay(alignment: .topLeading) { GuestGramProbes(hostID: access.endpoint.hostID) }
            #endif
            // A Gram push from a share's host, or the guest's own attachment posted there:
            // that host's feeds reload.
            .onReceive(PushCenter.shared.$guestGramArrival) { arrival in
                guard let arrival else { return }
                Task { await inbox.refresh(hostID: arrival.hostID) }
            }
    }

    @ViewBuilder
    private var shell: some View {
        let peers = self.peers
        if peers.count == 1, let only = peers.first {
            GuestHomeView(access: only, connect: { try inbox.connection(for: only) }, inbox: inbox,
                          onBack: onBack, onConnectOwnMachine: onConnectOwnMachine, onLeave: leftShare)
                .id(only.id)
        } else {
            let lead = peers.first ?? access
            TabView(selection: $tab) {
                VStack(spacing: 0) {
                    SectionTopBar(title: "Agents", leading: {
                        if let onBack {
                            SectionBackSlot(.leading) {
                                SectionBarButton(icon: "chevron.left", label: "Machines", identifier: "guest-home-back", action: onBack)
                            }
                        }
                    }) {
                        if let onBack {
                            SectionBackSlot(.trailing) {
                                SectionBarButton(icon: "chevron.left", label: "Machines", identifier: "guest-home-back", action: onBack)
                            }
                        }
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(lead.machineLabel).font(Typography.app(20, .bold))
                                    .accessibilityIdentifier("guest-home-title")
                                let hasFolders = peers.contains(where: \.isFolder)
                                let countLabel = hasFolders ? "\(peers.count) shares" : "\(peers.count) agents"
                                Text("Shared by \(lead.ownerName) · \(countLabel)")
                                    .font(Typography.app(14)).foregroundStyle(Palette.textDim)
                            }
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            ForEach(peers) { peer in
                                GuestHomeView(access: peer, connect: { try inbox.connection(for: peer) }, inbox: inbox,
                                              onOpenGram: { _ in tab = .gram },
                                              embedded: true, onBack: nil, onLeave: leftShare,
                                              statusBoard: statuses)
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                .background(Palette.ground.ignoresSafeArea())
                .tag(GuestHomeView.Tab.agents)
                .tabItem { Label("Agents", systemImage: "square.grid.2x2.fill") }

                if !inbox.shares.isEmpty {
                    GuestGramTab(inbox: inbox, active: tab == .gram)
                        .tag(GuestHomeView.Tab.gram)
                        .tabItem { Label("Gram", systemImage: "bubble.left.and.bubble.right") }
                        .badge(inbox.unreadTotal)
                }

                NavigationStack {
                    List(peers) { peer in
                        Button {
                            settingsConnection = try? connect(peer)
                            settingsAccess = peer
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(peer.displayTitle)
                                    Text(statuses.summaries[peer.id] ?? "connecting")
                                        .font(Typography.app(13)).foregroundStyle(Palette.textDim)
                                }
                            } icon: {
                                Image(systemName: peer.isFolder ? "folder" : "person.crop.circle")
                            }
                        }
                        .accessibilityIdentifier("guest-share-row")
                    }
                    .navigationTitle("Shared access")
                }
                .tag(GuestHomeView.Tab.settings)
                .tabItem { Label("Settings", systemImage: "gearshape") }
            }
            .tint(Palette.text)
            .sheet(item: $settingsAccess) { peer in
                SettingsView(mode: .guest(GuestSettingsShare(
                                access: peer, fingerprint: settingsConnection?.fingerprint,
                                client: settingsConnection?.client,
                                onLeave: {
                                    store.remove(peer)
                                    settingsAccess = nil
                                    settingsConnection = nil
                                    leftShare()
                                },
                                onConnectOwnMachine: onConnectOwnMachine.map { connect -> () -> Void in { settingsAccess = nil; connect() } })),
                             agents: [], host: peer.machineLabel,
                             onClose: { settingsAccess = nil })
            }
            .transformEnvironment(\.chatCoveredAbove) { [covered = settingsAccess != nil] in
                $0 = $0 || covered
            }
        }
    }

    private func leftShare() {
        if !store.groups.contains(where: { $0.id == SharedMachineGroup.Identity(access) }) {
            onLeave()
        }
    }
}

/// Each share's row state in a word or two ("omp · idle", "unavailable"), by grant id: the
/// rows post it, the machine's Settings list reads it.
@Observable
final class GuestShareStatusBoard {
    var summaries: [GuestAccess.ID: String] = [:]
}
