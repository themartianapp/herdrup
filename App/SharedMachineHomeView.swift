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
    @ObservedObject private var account = HerdrUpAccount.shared
    @StateObject private var inbox: GuestGramInbox
    @State private var settingsAccess: GuestAccess?
    @State private var settingsConnection: GuestConnection?
    @State private var settingsRoute: SettingsRouteRequest?
    /// What each grant's row last read, so the Settings list tells apart agents that share
    /// a name.
    @State private var statuses = GuestShareStatusBoard()
    @State private var tab: GuestHomeView.Tab = .agents
    @State private var openingSyncedID: AccountShare.ID?
    @State private var syncedOpenError: String?
    @State private var showingSignIn = false
    /// Holds back a switch between the one-share home and the machine list while any share has
    /// an open pane or pending folder navigation (#1395, #1410, #1411).
    @State private var homeSwitch = SharedMachineHomeSwitch()
    /// Voice settings requested from a single-home pane while closing it may release a deferred
    /// switch to the machine list (#1487).
    @State private var pendingSingleHomeVoiceSettings: GuestAccess?
    @Environment(\.displayScale) private var displayScale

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

    private var group: SharedMachineGroup? {
        store.groups.first { $0.id == SharedMachineGroup.Identity(access) }
    }

    private var peers: [GuestAccess] {
        group?.accesses ?? [access]
    }

    private var syncedShares: [AccountShare] {
        group?.synced ?? []
    }

    /// The share shown as the whole home, or nil for the machine's list of shares.
    private var singleHome: GuestAccess? {
        homeSwitch.singleHome(peers: peers, syncedCount: syncedShares.count)
    }

    /// True once sign-in and device enrolment have settled so the sign-in sheet can dismiss
    /// cleanly and shares can reconnect.
    private var accountReady: Bool {
        guard account.signedIn else { return false }
        if case .signingIn = account.busy { return false }
        if account.enrolment == .enrolling { return false }
        return true
    }

    var body: some View {
        shell
            .onChange(of: store.machines, initial: true) { _, machines in inbox.sync(machines) }
            .onChange(of: peers.map(\.id)) { _, ids in homeSwitch.prune(livePeers: ids) }
            .onChange(of: accountReady) { _, ready in
                guard ready else { return }
                statuses.signedOutIDs.removeAll()
                if showingSignIn && account.notice == nil {
                    showingSignIn = false
                }
            }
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
        let synced = self.syncedShares
        if let only = singleHome {
            GuestHomeView(access: only, connect: { try inbox.connection(for: only) }, inbox: inbox,
                          tab: $tab,
                          onOpenVoiceSettings: { peer in
                              pendingSingleHomeVoiceSettings = peer
                          },
                          onBack: onBack, onConnectOwnMachine: onConnectOwnMachine, onLeave: leftShare,
                          onHoldsHomeChange: { active in
                              if active { tab = .agents }
                              homeSwitch.setHold(active, for: only.id, inSingleHome: true)
                              if !active, let voicePeer = pendingSingleHomeVoiceSettings {
                                  pendingSingleHomeVoiceSettings = nil
                                  if singleHome == nil {
                                      openVoiceSettings(for: voicePeer)
                                  }
                              }
                          })
                .id(only.id)
        } else {
            let lead = peers.first ?? access
            let partition = SharedMachineHomePartition(
                peers: peers,
                synced: synced,
                accountSignedIn: account.signedIn,
                signedOutPeerIDs: statuses.signedOutIDs
            )
            let signedOutPeerIDs = Set(partition.signedOutPeers.map(\.id))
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
                                let totalCount = peers.count + synced.count
                                let hasFolders = peers.contains(where: \.isFolder) || synced.contains(where: \.isFolder)
                                let countLabel = hasFolders ? "\(totalCount) shares" : "\(totalCount) agents"
                                Text("Shared by \(lead.ownerName) · \(countLabel)")
                                    .font(Typography.app(14)).foregroundStyle(Palette.textDim)
                            }
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            ForEach(partition.activePeers) { peer in
                                GuestHomeView(access: peer, connect: { try inbox.connection(for: peer) }, inbox: inbox,
                                              tab: $tab,
                                              onOpenVoiceSettings: { openVoiceSettings(for: $0) },
                                              embedded: true, onBack: nil, onLeave: leftShare,
                                              statusBoard: statuses,
                                              onHoldsHomeChange: { homeSwitch.setHold($0, for: peer.id, inSingleHome: false) })
                            }
                            ForEach(partition.activeSynced) { share in
                                syncedShareRow(share)
                            }
                            if partition.showsSignedOutNotice {
                                GuestSignedOutNotice { showingSignIn = true }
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
                            settingsRoute = nil
                            settingsConnection = try? connect(peer)
                            settingsAccess = peer
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(peer.displayTitle)
                                    Text(signedOutPeerIDs.contains(peer.id) ? "signed out" : (statuses.summaries[peer.id] ?? "connecting"))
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
            .sheet(isPresented: $showingSignIn) {
                HerdrUpAccountSheet { showingSignIn = false }
            }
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
                             onClose: { settingsAccess = nil; settingsRoute = nil },
                             routeRequest: settingsRoute)
            }
            .transformEnvironment(\.chatCoveredAbove) { [covered = settingsAccess != nil || showingSignIn] in
                $0 = $0 || covered
            }
            .alert("Couldn't open share", isPresented: Binding(
                get: { syncedOpenError != nil },
                set: { if !$0 { syncedOpenError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(syncedOpenError ?? "")
            }
        }
    }

    private func openVoiceSettings(for peer: GuestAccess) {
        tab = .settings
        settingsRoute = SettingsRouteRequest(section: .voice)
        settingsConnection = try? connect(peer)
        settingsAccess = peer
    }

    /// An unopened account-synced share on this machine: folder shares render as a folder row
    /// ("Shared folder") with a folder glyph; agent shares render as a plain row ("From your
    /// account"). Tapping opens it via a returning hello with the account's statement.
    private func syncedShareRow(_ share: AccountShare) -> some View {
        let opening = openingSyncedID == share.id
        let subtitle = opening ? "Connecting…" : (share.isFolder ? "Shared folder" : "From your account")
        return Button {
            openSynced(share)
        } label: {
            HStack(alignment: .center, spacing: 0) {
                Color.clear.frame(width: DesignTokens.Space.rowLead, height: 1)
                Group {
                    if share.isFolder {
                        Image(systemName: "folder")
                            .font(.system(size: 18, weight: .regular))
                            .foregroundStyle(Palette.textDim)
                            .frame(width: DesignTokens.Size.avatarPhone, height: DesignTokens.Size.avatarPhone)
                            .background(Circle().fill(Palette.surfaceRaised))
                            .overlay(Circle().stroke(Palette.hairline, lineWidth: 1))
                    } else {
                        AgentAvatar(name: share.displayTitle, badge: .none, badgeLabel: "From your account")
                    }
                }
                .padding(.trailing, DesignTokens.Space.avatarGap)
                VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                    HStack(spacing: DesignTokens.Space.stackSmall) {
                        Text(share.displayTitle)
                            .font(.system(size: DesignTokens.Text.RowNamePhone.size * Typography.scale,
                                          weight: DesignTokens.Text.RowNamePhone.weight))
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                        Spacer(minLength: DesignTokens.Space.stackSmall)
                        if opening {
                            Spinner(diameter: 14, lineWidth: 1.75)
                                .foregroundStyle(Palette.text)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Palette.textFaint)
                                .accessibilityHidden(true)
                        }
                    }
                    Text(subtitle)
                        .font(.system(size: DesignTokens.Text.RowPreviewPhone.size * Typography.scale))
                        .foregroundStyle(opening ? Palette.text : Palette.textDim)
                        .lineLimit(1)
                }
                .padding(.trailing, DesignTokens.Space.rowTrail)
                .frame(maxWidth: .infinity)
                .frame(height: DesignTokens.Size.agentRowPhone * max(1, Typography.scale), alignment: .center)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Palette.hairline).frame(height: 1 / displayScale)
                        .padding(.trailing, DesignTokens.Space.rowTrail)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.listRow)
        .disabled(openingSyncedID != nil)
        .accessibilityIdentifier(share.isFolder ? "guest-synced-folder-row" : "guest-synced-share-row")
    }

    private func openSynced(_ share: AccountShare) {
        guard openingSyncedID == nil else { return }
        AppHaptics.impact(.light)
        openingSyncedID = share.id
        Task {
            do {
                try await store.open(share)
            } catch {
                syncedOpenError = GuestDevice.describe(error, machine: share.machineLabel)
            }
            openingSyncedID = nil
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
    /// Shares whose live poll reported `.signedOut`, so the machine home collapses them into
    /// its single signed-out notice even if `accountBound` was false locally.
    var signedOutIDs: Set<GuestAccess.ID> = []
}
