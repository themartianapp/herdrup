import SwiftUI
import Foundation
import Observation
import UIKit    // UIPasteboard (Copy diagnostics)
import UniformTypeIdentifiers
import StoreKit // Product / tip jar (Settings' Support section)
import UserNotifications // notification authorization status (Settings notify section)
import HerdrKit

// Phase 4, first real slice: terminal-first, on the merged pure-Swift transport.
// Connect over the Citadel transport, list agents, read a pane, render it.
// Termius-inspired dark. ANSI styling and gestures are follow-ups; plain
// monospace is a readable terminal v1.
/// The process entry. A UI test that reuses the running app (`HERDR_UITEST_REUSE`,
/// App/UITestReset.swift) runs `UITestReuseApp`, whose root can be torn down and rebuilt.
/// Every other run, and every release build, runs `HerdrApp` with nothing around RootView:
/// any view layer there changes how RootView's alerts present (HerdrUpAccountTests'
/// sign-out alert lost its tap under one, #1053).
@main
enum HerdrMain {
    @MainActor static func main() {
        #if DEBUG
        if UITestReset.usesResettableRoot {
            if UITestConfig.hostsInAppTests { UITestConfig.expectInAppTests(within: 60) }
            UITestReuseApp.main()
            return
        }
        #endif
        HerdrApp.main()
    }
}

struct HerdrApp: App {
    // The app is otherwise pure SwiftUI; the adaptor is only for APNs registration + notification
    // callbacks, which have no SwiftUI equivalent. It bridges to PushCenter; RootView does the rest.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        Self.launch()
    }

    /// What every launch does before the first view exists (UITestReuseApp's too).
    static func launch() {
        // Start the tip-jar transaction listener at launch (mirroring PushCenter), so a
        // transaction that completes outside a purchase() call — e.g. an Ask-to-Buy
        // approved later — is finished promptly instead of waiting for Settings to open.
        _ = TipStore.shared
        // Chat's column width became the width Chat and Gram share (#541): keep the reader's.
        ConversationColumnWidth.migrate(.standard)
        #if DEBUG
        // A mock run starts clean: no downloaded gram files, the default column width, no
        // star prompt answered. A UI test reusing the app gets the same at each reset.
        UITestReset.launchResets()
        UITestReset.listen()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .onOpenURL(perform: Self.open)
        }
    }

    /// Every launch's URL handling (UITestReuseApp's too).
    static func open(_ url: URL) {
        // A pairing link (herdrup://pair#…) opens its confirmation; nothing
        // connects before the person taps Connect.
        if PairingRouter.isPairingLink(url) {
            PairingRouter.shared.open(url.absoluteString)
            return
        }
        // An MCP OAuth connection link (herdrup://mcp-connect?gateway=…&request=…)
        // opens the approval sheet (cold start, warm, signed out, or unlock).
        if McpConnectRouter.isConnectLink(url) {
            McpConnectRouter.shared.open(url)
            return
        }
        // A guest invite (herdrup://guest-invite#…, or the relay's https /i/… page)
        // opens the Accept screen; everything else is the agent deep link.
        if GuestInviteRouter.isInviteLink(url) {
            GuestInviteRouter.shared.open(url.absoluteString)
            return
        }
        guard let paneID = AgentActivityDeepLink.agentID(from: url) else { return }
        PushCenter.shared.tapped(paneID: paneID)
    }
}

// Palette / Typography / status tokens now live in DesignSystem.swift.


struct RootView: View {
    // Owns the transport (so disconnect can `close()` it — that's the transport's
    // method, not the client's), the credentials (to rebuild on reconnect), and
    // the pin policy (to forget a host key on a verified rotation).
    @State private var transport: CitadelTransport?
    @State private var client: HerdrClient?
    @State private var credentials: SSHCredentials?
    /// Self-contained offline demo session (`DemoTransport`). Never touches saved hosts,
    /// Keychain, push, Live Activities, caches, or the network.
    @State private var demoClient: HerdrClient?
    #if DEBUG
    @State private var mockDisconnected = false
    #endif
    @State private var session = 0   // bumped to force a fresh load on reconnect
    /// Single in-flight lifecycle recovery probe shared by foreground return and
    /// `NWPathMonitor` transitions so duplicate probes/resets never race.
    @State private var transportRecoveryTask: Task<Void, Never>?
    @State private var transportRecoveryToken = 0
    /// The connected machine's sessions as last seen, so a session switch starts from them (#386).
    @State private var sessionCache = SessionSwitchCache()
    /// #377: after a machine is tapped, the machine list stays up (its row reads
    /// "Connecting…") until the first agent list arrives, the attempt fails, or a short
    /// cap passes; only then does the Agents screen slide in. `homeShown` gates that.
    @State private var homeShown = false
    /// Bumped per connect, so a superseded attempt's reveal cannot fire late.
    @State private var connectGeneration = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    private let pins = KeychainHostKeyPolicy.shared
    // The APNs token + tapped-notification target live here (in PushCenter), not in the
    // `.id(session)` home view, so they survive a reconnect. RootView owns the client, so it is what
    // (re)sends the token to the server whenever a connection exists.
    @ObservedObject private var push = PushCenter.shared
    /// Per-agent push mutes (the terminal header's ⋯ menu). Observed so a toggle
    /// re-registers the device immediately (like the category prefs below).
    @ObservedObject private var mute = MuteStore.shared
    // The #90 Live Activity's per-activity push token lives here (survives reconnect like the
    // device token); RootView registers it with the server so the widget updates in the background.
    @ObservedObject private var liveActivity = LiveActivityController.shared
    // Mirror the Settings push toggles here so a change WHILE CONNECTED re-registers the new prefs
    // with the server (and can surface the permission prompt if a category was just enabled) —
    // otherwise a toggle would only take effect on the next connect/reconnect. Keys + defaults match
    // SettingsView exactly; @AppStorage observes UserDefaults app-wide, so SettingsView's writes fire
    // the onChange handlers below even though they live on different views.
    @AppStorage("notify.needsInput") private var notifyNeedsInput = true
    @AppStorage("notify.dies") private var notifyDies = true
    @AppStorage("notify.finishes") private var notifyFinishes = false
    @AppStorage("notify.finishesMineOnly") private var notifyFinishesMineOnly = false
    @AppStorage("notify.gram") private var notifyGram = true
    /// UI text-size multiplier (the "Text size" setting). Applied to `Typography`
    /// so all app chrome scales; the terminal has its own font control.
    @AppStorage("ui.fontScale") private var uiFontScale: Double = 1.0
    /// Guest access (#312): machines shared with this phone, the invite waiting on the
    /// Accept screen, and the shared machine whose home is open (it takes precedence
    /// over the owner session, which stays connected underneath).
    @ObservedObject private var sharedMachines = SharedMachinesStore.shared
    @ObservedObject private var invites = GuestInviteRouter.shared
    /// Pairing a machine (#126): the scanner, or the confirmation for a pasted or linked code.
    @ObservedObject private var pairing = PairingRouter.shared
    /// The HerdrUp account (#698): its notices show over whatever is on screen.
    @ObservedObject private var herdrupAccount = HerdrUpAccount.shared
    /// Browsers asking to reach this account's machines (web owner access, I1).
    @ObservedObject private var webAccess = WebAccessApprovals.shared
    /// Devices of this account asking to be paired with its machines (pair from another device).
    @ObservedObject private var pairApprovals = PairApprovals.shared
    /// AI app OAuth connection requests (`herdrup://mcp-connect`).
    @ObservedObject private var mcpConnect = McpConnectRouter.shared
    @State private var openGuest: GuestAccess?
    /// A guest's Settings › Connect your own machine closed the share: the machine list
    /// shows with its owner setup open.
    @State private var ownerSetupRequested = false
    #if DEBUG
    /// The `guest`/`guestmachine` mock closed its share (Connect your own machine).
    @State private var mockShareClosed = false
    /// `HERDR_MOCK_OWNER_SESSION=1`: the `guest`/`guestmachine` mock keeps an owner session
    /// under its share, so closing the share shows the owner's home.
    nonisolated static var mockOwnerSession: Bool { UITestConfig.environment["HERDR_MOCK_OWNER_SESSION"] == "1" }
    #endif
    /// Whether launch already decided to open the only shared machine.
    @State private var didAutoOpenGuest = false
    /// The connection's Gram downloads (#574): here, above the tab view and the split view,
    /// so a download started on the Gram page keeps going on Agents. Cancelled when the
    /// connection goes (`disconnect`, `reconnect`, `switchSession`).
    @State private var gramDownloads = GramDownloadStore()

    #if DEBUG
    /// One stable driver instance for the whole stress-test process. Recreating it
    /// during a SwiftUI body evaluation would reset its call and gesture counters.
    private static let rosterStressDriver = RosterStressDriver()
    #endif

    var body: some View {
        // Apply the user's text-size multiplier before the tree renders. Do NOT
        // key the content on it (`.id()`) — that would change identity and reset
        // the home tab / terminal panes / scroll on every step. Instead, the
        // views that render chrome observe `@AppStorage("ui.fontScale")` (Settings
        // directly; the home reads it too), so their bodies
        // re-run at the new `Typography.scale` with their @State intact.
        Typography.scale = CGFloat(min(1.4, max(0.9, uiFontScale)))
        return Group {
            #if DEBUG
            if let mock = ScreenshotMock.mode {
                if UITestConfig.environment["HERDR_DESKTOPREF_CAPTURE"] == "1" {
                    let _ = DesktopReferenceMock.prepared
                    mockView(mock)
                        .transaction { $0.disablesAnimations = true; $0.animation = nil }
                        .overlay(alignment: .topLeading) { DesktopReferenceProbe().frame(width: 1, height: 1) }
                } else {
                    mockView(mock)
                }
            } else {
                liveContent
            }
            #else
            liveContent
            #endif
        }
        .uiTestMotion()
        // Voice commands work on every screen: their listening line and results sit on top.
        .overlay(alignment: .top) { VoiceCommandHUD() }
        // The voice shortcut (Settings › Voice), from a hardware keyboard.
        .background { VoiceKeyboardBindings() }
        .preferredColorScheme(.dark)
        .environment(\.gramDownloads, gramDownloads)
        // The HerdrUp account (#698): confirm the session, sync, and show what it has to say
        // wherever the person is (the account page shows its own).
        .task { HerdrUpAccount.shared.start() }
        .accountNoticeAlert(herdrupAccount, root: true)
        .fullScreenCover(item: $invites.pending) { pending in
            inviteAccept(pending.invite)
        }
        .alert("Can't open this invite", isPresented: Binding(
            get: { invites.failure != nil },
            set: { if !$0 { invites.failure = nil } }
        )) {
            if invites.retryText != nil {
                Button("Try Again") { invites.retry() }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(invites.failure ?? "")
        }
        .sheet(item: $pairing.pending) { pending in
            PairingSheet(store: SavedHostsStore.shared, initialPayload: pending.payload,
                         activeConnection: activeConnectionLabel) { nickname in
                openPairedMachine(nickname)
            }
        }
        // An invite, pairing code, or root browser/device approval sheet opened over a live pane
        // covers its chat and blocks hardware dictation triggers (`chatCoveredAbove`).
        .transformEnvironment(\.chatCoveredAbove) { [covered = rootCoveredByModal] in
            $0 = $0 || covered
        }
        .alert("Can't use this pairing code", isPresented: Binding(
            get: { pairing.failure != nil },
            set: { if !$0 { pairing.failure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(pairing.failure ?? "")
        }
        .onAppear { autoOpenSharedMachine() }
        // A share left on another device of the account (#700) leaves this one too: its open
        // home closes once nothing on its machine remains.
        .onChange(of: sharedMachines.machines) { _, machines in
            guard let open = openGuest else { return }
            let machine = SharedMachineGroup.Identity(open)
            if !machines.contains(where: { SharedMachineGroup.Identity($0) == machine }) { openGuest = nil }
        }
        // A tapped push for an agent shared with this phone opens that share (its home picks
        // the Gram tab or the terminal), in place of whatever screen is showing. A share the
        // phone no longer holds opens nothing.
        .onReceive(push.$pendingGuest) { route in
            guard let route else { return }
            guard let share = route.access(in: sharedMachines.machines) else {
                push.pendingGuest = nil
                return
            }
            if openGuest?.id != share.id { openGuest = share }
        }
        // Shares with push on hold this phone's token too: a new one is registered with each.
        .onChange(of: push.deviceToken) { _, _ in
            GuestPushCenter.shared.deviceTokenChanged(shares: sharedMachines.machines)
            pairApprovals.registerPush()
        }
        // A pair request's push (tapped, or arriving in the foreground) opens "Pair ‹device›?".
        .onReceive(push.$pendingPairRequest) { id in
            guard let id else { return }
            push.pendingPairRequest = nil
            Task { await pairApprovals.openPushed(id) }
        }
        // Pair requests push to this device once it is enrolled with an account that offers them.
        .onChange(of: herdrupAccount.enrolment, initial: true) { _, _ in pairApprovals.registerPush() }
        .onChange(of: herdrupAccount.health) { _, _ in pairApprovals.registerPush() }
        .onChange(of: herdrupAccount.signedIn) { _, signedIn in
            if !signedIn { pairApprovals.forgetPush() }
        }
        // Reclaim gram attachment staging left by a PREVIOUS session (a crash or a
        // jetsam kill runs no cleanup) here rather than on the Gram page: bytes from a
        // killed session — up to ten 100 MB attachments — would otherwise survive every
        // launch in which the user never opens the Gram tab.
        .task {
            await ComposerStaging.sweepAbandonedOffMainActor()
            await GramView.Downloads.sweepAbandonedStagingOffMainActor()
        }
        // Back in the foreground the held request channels may have died with the
        // network while the app was suspended (#391): have each ping before its next
        // request instead of letting that request find out by timing out.
        // Going to the background, close the guest relay sessions kept open between
        // calls (a suspended socket dies with the network); the next call connects afresh.
        .onChange(of: scenePhase) { _, phase in
            VoiceCommandCenter.shared.handleScenePhase(phase)
            if phase == .background { RelayTransport.closeReusedSessions() }
            guard phase == .active else { return }
            recoverTransportAfterLifecycleChange()
        }
        // Network path transition (Wi-Fi ↔ cellular, Tailscale utun, or reconnect):
        // coalesce onto the single lifecycle recovery owner so one probe checks the
        // SSH socket and input channels are reset only if the transport actually dropped.
        .onReceive(NotificationCenter.default.publisher(for: .herdrNetworkPathChanged)) { _ in
            recoverTransportAfterLifecycleChange()
        }
        // The anonymous daily usage ping: on launch and on every return to the foreground,
        // connected or not; `UsagePing` sends at most one a UTC day (see `UsagePingLaunch`).
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                UsagePingLaunch.foregrounded()
                HerdrUpAccount.shared.foregrounded()
                VoicePreferencesStore.shared.refreshFromKeychain()
            }
            DJIMicController.shared.handleScenePhase(phase)
            // Browsers asking for approval are listed only in the foreground (no push, §5.9).
            webAccess.setActive(phase == .active)
            pairApprovals.setActive(phase == .active)
        }
        // "Approve a browser?" opens over whatever is on screen; the account page shows its own.
        .webAccessApprovalSheet(webAccess, active: !herdrupAccount.screenVisible)
        // "Pair ‹device›?" likewise.
        .pairApprovalSheet(pairApprovals, active: !herdrupAccount.screenVisible)
        // "Connect ‹AI app›?" from a herdrup://mcp-connect deep link.
        .sheet(item: $mcpConnect.pending, onDismiss: {
            mcpConnect.presentQueuedIfNeeded()
        }) { pending in
            let backend: any McpConnectBackend = {
                #if DEBUG
                if let mock = mcpConnect.mockAPI { return mock }
                #endif
                return LiveMcpConnectBackend(
                    coordinator: mcpConnect.coordinator,
                    session: herdrupAccount.session
                )
            }()
            McpConnectSheet(
                pending: pending,
                backend: backend,
                onBusyChange: { mcpConnect.setBusy($0, id: pending.id) },
                onApproved: { mcpConnect.notifyApproved() },
                onClose: { mcpConnect.dismiss(id: pending.id) }
            )
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .task {
            #if DEBUG
            mcpConnect.launchMockIfConfigured()
            #endif
        }
    }

    private var rootCoveredByModal: Bool {
        let rootAccountOverlaysActive = !herdrupAccount.screenVisible
        return invites.isPresentingCover
            || pairing.isPresentingCover
            || herdrupAccount.isPresentingNotice(root: true)
            || webAccess.isPresentingSheet(active: rootAccountOverlaysActive)
            || pairApprovals.isPresentingSheet(active: rootAccountOverlaysActive)
            || mcpConnect.isPresentingSheet
    }

    @ViewBuilder
    private var liveContent: some View {
        if let openGuest {
            SharedMachineHomeView(
                access: openGuest,
                onBack: { self.openGuest = nil },
                onConnectOwnMachine: { connectOwnMachine() },
                onLeave: { self.openGuest = nil })
            .id(openGuest.id)
        } else if let demoClient {
            TerminalHomeView(
                client: demoClient,
                onDisconnect: { leaveDemo() },
                host: DemoTransport.hostLabel,
                onTrustHostKey: { _ in false },
                isDemo: true
            )
            .id("demo")
            .transition(reduceMotion ? .opacity : .push(from: .trailing))
        } else if let client, let credentials, homeShown {
            TerminalHomeView(
                client: client,
                onDisconnect: { disconnect() },
                host: credentials.host,
                hostKey: SessionChoice.storeKey(credentials),
                session: credentials.session,
                onSwitchSession: { switchSession(to: $0) },
                sessionCache: sessionCache,
                onReconnect: { reconnect() },
                onTrustHostKey: { fingerprint in trustAndReconnect(credentials, fingerprint: fingerprint) }
            )
            .id(session)
            .environment(\.guestMachineLabel, Self.hostLabel(for: credentials))
            .environment(\.connectionMachineKey, SessionChoice.machineKey(credentials))
            .environment(\.connectionNamedSession, (credentials.session ?? "default") != "default")
            // A device token can arrive AFTER connect (the APNs callback is async + independent of
            // SSH); register it whenever it lands while connected.
            .onChange(of: push.deviceToken) { _, _ in registerPush() }
            // The Live Activity push token also arrives async (after start) and can rotate; register
            // it whenever it lands so the server can push widget updates while the app is closed.
            // initial: true so a token that arrived BEFORE this connected subtree mounted (or a
            // reclaimed activity's existing token) is registered on appear, not silently missed.
            .onChange(of: liveActivity.pushToken, initial: true) { _, _ in registerActivityPush() }
            // A push-category toggle flipped in Settings while connected: re-register the new prefs
            // (and prompt if a category was just enabled), instead of waiting for a reconnect.
            .onChange(of: notifyNeedsInput) { _, _ in pushPrefsChanged() }
            .onChange(of: notifyDies) { _, _ in pushPrefsChanged() }
            .onChange(of: notifyFinishes) { _, _ in pushPrefsChanged() }
            .onChange(of: notifyFinishesMineOnly) { _, _ in pushPrefsChanged() }
            .onChange(of: notifyGram) { _, _ in pushPrefsChanged() }
            // A per-agent mute toggled in the terminal header: re-register the new set
            // so the daemon starts/stops skipping that pane's pushes immediately.
            .onChange(of: mute.mutedPanes) { _, _ in registerPush() }
            .transition(reduceMotion ? .opacity : .push(from: .trailing))
        } else {
            // First launch on a device with nothing set up: sign in (1B) first, or set up
            // without an account, which is this list exactly as before.
            AccountOnboardingGate(onTryDemo: { startDemo() }) {
                ConnectView(onConnect: { connect($0) }, onOpenShared: { openGuest = $0 },
                            onTryDemo: { startDemo() },
                            connecting: client == nil ? nil : credentials,
                            ownerSetupRequested: $ownerSetupRequested)
            }
            .transition(reduceMotion ? .opacity : .push(from: .trailing))
        }
    }

    /// A guest's Settings › Connect your own machine: close the share (it stays in the list).
    /// With no owner session that lands on the machine list, its "Connect your own machine"
    /// setup open. With one kept underneath, it lands on the owner's home and opens the pairing
    /// sheet, the owner's own way to add a machine while connected (its confirmation says
    /// the current session stays); adding an SSH host stays on the machine list behind
    /// Disconnect, as for any owner.
    private func connectOwnMachine() {
        let ownerSession = ownerSessionKept
        #if DEBUG
        mockShareClosed = true
        #endif
        openGuest = nil
        guard ownerSession else {
            ownerSetupRequested = true
            return
        }
        // After the share's home (and a multi-share Settings sheet on it) has gone: a sheet
        // asked for while another is dismissing is dropped.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            PairingRouter.shared.scan()
        }
    }

    /// Whether an owner session sits under an open share: `liveContent` shows its home once
    /// the share closes.
    private var ownerSessionKept: Bool {
        #if DEBUG
        if ScreenshotMock.mode != nil { return Self.mockOwnerSession }
        #endif
        return client != nil && credentials != nil && homeShown
    }

    /// The machine this phone is connected to, named as the confirmation shows it, so pairing
    /// another asks before replacing it (as a scanned code always has).
    private var activeConnectionLabel: String? {
        guard client != nil, let credentials else { return nil }
        return Self.hostLabel(for: credentials)
    }

    /// The person tapped "Open it" on a machine they just paired: close what is showing (the
    /// session, a shared machine's home — the share stays in the list) and connect to it,
    /// here and now. Nothing is handed to the machine list to act on later, so returning to
    /// that list never connects by itself.
    private func openPairedMachine(_ nickname: String) {
        let store = SavedHostsStore.shared
        openGuest = nil
        if client != nil { disconnect() }
        // Just saved with its key, so this is ready. If not, the machine list shows the new
        // row, and tapping it explains what is missing.
        guard let saved = store.hosts.first(where: { $0.nickname == nickname }),
              case .ready(let creds) = store.connection(for: saved)
        else { return }
        #if DEBUG
        // The mock list (`list`) stands in for a connection with its own flag.
        if ScreenshotMock.mode != nil {
            mockDisconnected = false
            return
        }
        #endif
        connect(creds)
    }

    private func autoOpenSharedMachine() {
        #if DEBUG
        guard ScreenshotMock.mode == nil else { return }
        #endif
        guard !didAutoOpenGuest else { return }
        didAutoOpenGuest = true
        if SavedHostsStore.shared.hosts.isEmpty, sharedMachines.groups.count == 1 {
            openGuest = sharedMachines.groups.first?.accesses.first
        }
    }

    /// The Accept screen for an invite that arrived as a link, a paste or a scan.
    private func inviteAccept(_ invite: GuestInvite) -> some View {
        GuestAcceptView(
            invite: invite,
            fingerprint: try? GuestDevice.identity().fingerprint,
            accept: { bind in
                let identity = try GuestDevice.identity()
                return try await GuestSession.accept(invite, identity: identity, device: UIDevice.current.model,
                                                     bindToAccount: bind, statements: AccountGuestStatements())
            },
            onAccepted: { access in
                sharedMachines.add(access)
                invites.pending = nil
                openGuest = access
            },
            onCancel: { invites.pending = nil })
    }

    /// Send the APNs token (with the current category prefs) to the server, if we have both a live
    /// client and a token. Idempotent + fire-and-forget — a server without the method just throws.
    /// The relay capability rides along when enrollment succeeded (usually from cache); without it
    /// the token is still registered, so a machine with its own APNs key keeps pushing.
    private func registerPush(with explicitClient: HerdrClient? = nil, credentials explicitCredentials: SSHCredentials? = nil) {
        // Prefer the client the caller JUST built (connect/reconnect pass it in) over the @State
        // `client`, which the SwiftUI setter may not have published through yet on the same tick.
        guard let client = explicitClient ?? self.client, let token = push.deviceToken else { return }
        let routeCredentials = explicitCredentials ?? credentials
        Task { @MainActor in
            let capability = await PushCenter.relay.capability(kind: .device, token: token)
            // Read the prefs AFTER enrolling (which can take up to its timeout), so a toggle
            // flipped meanwhile is not overwritten by this call's older snapshot.
            let p = PushCenter.Prefs.current
            let muted = Array(MuteStore.shared.mutedPanes)
            do {
                try await client.registerDevice(token: token, needsInput: p.needsInput, dies: p.dies, finishes: p.finishes, gram: p.gram, mutedPanes: muted, relayCapability: capability)
            } catch {
                return
            }
            // This daemon may now push questions with answer buttons (#483); they name it by its
            // install id, so remember which connection reaches that id for when one is pressed.
            guard let routeCredentials,
                  let machineID = try? await client.agentListing().originMachineID else { return }
            AskPushAnswer.recordRoute(machineID: machineID, credentials: routeCredentials)
        }
    }

    /// Register the current Live Activity push token with the server, if we have both a live client
    /// and a token. Idempotent + best-effort — mirrors registerPush; a server without the method
    /// just throws, and the widget still updates in the foreground.
    private func registerActivityPush(with explicitClient: HerdrClient? = nil) {
        guard let client = explicitClient ?? self.client, let token = liveActivity.pushToken else { return }
        Task {
            let capability = await PushCenter.relay.capability(kind: .activity, token: token)
            try? await client.registerActivity(token: token, relayCapability: capability)
        }
    }

    /// A push-category toggle changed while connected: re-register the current prefs with the server so the
    /// change takes effect immediately (registerPush is a no-op until a device token exists), AND request the
    /// permission prompt — so a user who connected with every category OFF (nothing to prompt for then) and
    /// later enables one gets asked NOW, instead of never. requestAuthorizationIfWanted self-guards on
    /// `anyEnabled` and skips under ScreenshotMock, and iOS shows the alert at most once per install (later
    /// calls return the existing status silently), so this is safe + idempotent to call on every toggle.
    private func pushPrefsChanged() {
        registerPush()
        AppDelegate.requestAuthorizationIfWanted()
    }

    #if DEBUG
    /// Renders a screen from MockTransport (no connection, no key) so the buildbox
    /// can screenshot the list/pane views safely.
    @ViewBuilder
    private func mockView(_ mode: ScreenshotMock) -> some View {
        let mockClient = HerdrClient(transport: MockTransport())
        switch mode {
        case .resize, .control:
            TerminalInteractionRoot(control: mode == .control)
        case .account, .onboarding:
            if let demoClient {
                TerminalHomeView(
                    client: demoClient,
                    onDisconnect: { leaveDemo() },
                    host: DemoTransport.hostLabel,
                    onTrustHostKey: { _ in false },
                    isDemo: true
                )
                .id("demo")
            } else if case .account = mode {
                AccountMockRoot(onTryDemo: { startDemo() })
            } else {
                ConnectView(onConnect: { _ in }, onTryDemo: { startDemo() })
            }
        case .pairingGuidance:
            ZStack {
                Palette.ground.ignoresSafeArea()
                PairingCommandGuidance().padding(24)
            }
        case .list:
            if mockDisconnected {
                ConnectView { _ in mockDisconnected = false }
            } else {
                ListScreenshotHarness(client: mockClient, onDisconnect: { mockDisconnected = true })
            }
        case .archivedClose:
            TerminalHomeView(client: HerdrClient(transport: ForgetCapableMockTransport()), onDisconnect: {},
                             onTrustHostKey: { _ in false }, livePaneIDs: MockWireFixtures.demoLivePaneIDs)
        case .promptLog:
            TerminalHomeView(client: HerdrClient(transport: PromptLogMockTransport()), onDisconnect: {},
                             onTrustHostKey: { _ in false }, livePaneIDs: MockWireFixtures.demoLivePaneIDs)
        case .needsYou:
            VStack(spacing: 0) {
                if NeedsYouMockTransport.manualWaiting {
                    Button("Start waiting") { NeedsYouMockTransport.startWaiting() }
                        .accessibilityIdentifier("fixture-start-waiting")
                        .buttonStyle(.bordered)
                        .padding(8)
                }
                TerminalHomeView(client: HerdrClient(transport: NeedsYouMockTransport()), onDisconnect: {},
                                 onTrustHostKey: { _ in false })
            }
        case .cachedHome:
            // Slow-network fix 4: a cold start whose agent.list is slow. The cache holds the
            // last launch's roster, so the rows and the "Updating" mark show at once and the
            // fresh roster replaces them when the mock answers.
            TerminalHomeView(client: CachedHomeMock.client(), onDisconnect: {},
                             onTrustHostKey: { _ in false })
        case .folders:
            let _ = AgentFoldersMockTransport.prepared
            TerminalHomeView(client: HerdrClient(transport: AgentFoldersMockTransport()), onDisconnect: {},
                             onTrustHostKey: { _ in false }, livePaneIDs: AgentFoldersMockTransport.livePaneIDs)
        case .serverUpdate:
            TerminalHomeView(client: HerdrClient(transport: ServerUpdateMockTransport()), onDisconnect: {},
                             host: ServerUpdateMock.host, onTrustHostKey: { _ in false },
                             livePaneIDs: MockWireFixtures.demoLivePaneIDs)
        case .ordinaryHerdr:
            TerminalHomeView(client: HerdrClient(transport: OrdinaryHerdrMockTransport()), onDisconnect: {},
                             host: OrdinaryHerdrMock.host, onTrustHostKey: { _ in false })
        case .desktopReference:
            // Herdrup Desktop's reference screenshots (herdrup-desktop#16): no animation, so
            // every capture of a state is the same picture. See DesktopReferenceMock.
            let _ = DesktopReferenceMock.prepared
            TerminalHomeView(client: HerdrClient(transport: DesktopReferenceMockTransport()), onDisconnect: {},
                             host: DesktopReferenceMock.state == .settings ? "reference-hub" : "",
                             onTrustHostKey: { _ in false })
                .transaction { $0.disablesAnimations = true; $0.animation = nil }
                .overlay(alignment: .topLeading) { DesktopReferenceProbe().frame(width: 1, height: 1) }
        case .sessions:
            SessionsMockHome()
        case .liveEvents, .liveEventsLegacy, .rosterLive:
            // The live status stream receipt: `liveevents` is an events_v2 daemon whose
            // rows change only through streamed events, `liveevents-legacy` an older
            // daemon that must keep the 5 s agent.list poll. `rosterlive` is the events_v2
            // daemon with 105 agents and a burst of status events: the render budget
            // receipt for the watchdog hang.
            LiveEventsHarness(driver: LiveEventsDriver.shared)
        case .rosterStress:
            // Many rows move between sections while the UI test continuously scrolls.
            // The short poll interval is DEBUG-only and turns several production poll
            // boundaries into a bounded simulator receipt.
            ZStack(alignment: .topTrailing) {
                TerminalHomeView(
                    client: HerdrClient(transport: MockTransport(rosterDriver: Self.rosterStressDriver)),
                    onDisconnect: {},
                    onTrustHostKey: { _ in false },
                    agentListPollIntervalNanoseconds: 50_000_000,
                    forceEagerAgentRosterStack: true,
                    onAgentListScrollPhaseChange: Self.rosterStressDriver.recordScrolling,
                    onEagerAgentRosterStackAppear: Self.rosterStressDriver.recordEagerStackVisible,
                    onAgentListDisplayedRosterChange: Self.rosterStressDriver.recordRosterPublication
                )
                // Let the UI test establish a real top-of-list precondition before
                // scroll-time refreshes begin. This DEBUG-only transparent control
                // avoids making corrective precondition gestures change the roster.
                RosterStressArmControl(driver: Self.rosterStressDriver)
                    // CLEAR OF THE CONTROL CENTER CORNER. Pinned top-trailing it sat at
                    // (380,84), inside the top-right region where a downward system swipe
                    // starts, and a synthesized tap whose touch-up arrived late was taken
                    // by the system gesture gate: CI 39116174699 logged `touch cancelled
                    // ... _UISystemGestureGateGestureRecognizer=ended` for it, the driver
                    // never armed, and the receipt failed later as "not promoted after
                    // returning to idle". Inset from both edges, and trailing of the
                    // rows' centre so it never covers a row's hit point.
                    .padding(.top, 160)
                    .padding(.trailing, 48)
            }
        case .pane:
            NavigationStack {
                TerminalPaneContent(client: mockClient, paneID: "w1:p1", title: "jarvis",
                                 agent: MockTransport.demoPaneAgent)
            }
        case .settings:
            SettingsView(mode: .owner(mockClient), agents: [], host: "mac.tail-scale.ts.net")
        case .share:
            GuestShareMock.paneView()
        case .sharedAccess:
            GuestShareMock.settingsView()
        case .sharedAccessHome:
            GuestShareMock.homeView()
        case .htmlPreview:
            HtmlPreviewHarness()
        case .widgets:
            WidgetGallery()
                // The gallery test's Lock Screen shot needs a REAL activity on the system's own
                // glass, which the gallery's material only approximates. Its last launch passes
                // HERDR_WIDGET_ACTIVITY=end to clear it, so no later test runs under the banner.
                .overlay(alignment: .bottom) { WidgetActivityProbe() }
        case .fileViewers:
            ChatFileViewerGallery()
        case .scroll:
            // A REAL SwiftTerm pane (not a stub) fed 200 lines of scrollback, so the
            // HerdrUITests swipe exercises the actual library scroll path — the only
            // test that proves the SwiftTerm 1.15.0 scroll fix on device.
            NavigationStack {
                TerminalPaneContent(client: HerdrClient(transport: MockTransport(scrollback: true)),
                                 paneID: "w1:p1", title: "scrolltest",
                                 agent: MockTransport.demoPaneAgent)
            }
        case .ccscroll:
            // A REAL SwiftTerm pane in mouse-mode on the normal buffer (Claude Code's shape).
            // CCScrollDriver stands in for Claude Code: it redraws shifted
            // content when the app SENDS it an SGR wheel event, so the HerdrUITests
            // swipe proves the mouse-mode scroll path end to end.
            NavigationStack {
                TerminalPaneContent(client: HerdrClient(transport: MockTransport(ccDriver: CCScrollDriver.shared)),
                                 paneID: "w1:p1", title: "claude",
                                 agent: MockTransport.demoPaneAgent)
            }
        case .busyScroll:
            // A REAL SwiftTerm pane that keeps RECEIVING OUTPUT, so auto-follow writes
            // contentOffset continuously. The receipt is the INVERSE of the scroll-tap guard:
            // on a pane merely following output, a tap MUST still take focus. Review found
            // that recording every contentOffset write suppressed exactly this case — the
            // common one while an agent is working.
            NavigationStack {
                TerminalPaneContent(client: HerdrClient(transport: MockTransport(scrollback: true, busyOutput: true)),
                                 paneID: "w1:p1", title: "busytest",
                                 agent: MockTransport.demoPaneAgent)
            }
        case .backfill:
            // A REAL SwiftTerm pane whose LIVE stream carries only the short one-screen seed,
            // while agent.read (source=recent, ansi) returns ~1000 numbered lines of history —
            // so the scrollback a swipe-up reveals can ONLY have come from the connect-time
            // backfill (the scrollback receipt for open/refresh history).
            NavigationStack {
                TerminalPaneContent(client: HerdrClient(transport: MockTransport(backfill: true)),
                                 paneID: "w1:p1", title: "backfill",
                                 agent: MockTransport.demoPaneAgent)
            }
        case .keyframeHistory:
            // A REAL SwiftTerm pane whose stream drops once and reconnects in place. History
            // exists ONLY in the reconnect's keyframe — the reconnect-history receipt.
            NavigationStack {
                TerminalPaneContent(client: HerdrClient(transport: MockTransport(keyframeHistory: KeyframeHistoryDriver())),
                                 paneID: "w1:p1", title: "keyframehistory",
                                 agent: MockTransport.demoPaneAgent)
            }
        case .keyframeHistoryRead:
            // A REAL SwiftTerm pane on a current (herdr#301) server: every keyframe carries
            // history and the mount-time history read is held, so the probe shows whether the
            // app cancels that read once the first keyframe has made it redundant.
            NavigationStack {
                TerminalPaneContent(client: HerdrClient(transport: MockTransport(
                                        keyframeHistory: KeyframeHistoryDriver(historyFromFirstKeyframe: true))),
                                 paneID: "w1:p1", title: "keyframehistoryread",
                                 agent: MockTransport.demoPaneAgent)
            }
            .overlay(alignment: .topLeading) { KeyframeHistoryReadProbe() }
        case .historyPaging:
            // A REAL SwiftTerm pane on a `pane_history` server: scrolling near the top of the
            // keyframe's history pages older rows in; the probe logs each request's cursor.
            NavigationStack {
                TerminalPaneContent(client: HerdrClient(transport: MockTransport(historyPaging: HistoryPagingDriver())),
                                 paneID: "w1:p1", title: "historypaging",
                                 agent: MockTransport.demoPaneAgent)
            }
            .overlay(alignment: .topLeading) { HistoryPagingProbe() }
        case .paging:
            // Three distinctively-named agents in the real keep-mounted container. A swipe
            // fronts the neighbour and the header heading changes (ALFA→BRAVO→ALFA) — the
            // swipe-between-agents receipt. The pane ids are NOT in the mock agent.list, so
            // reresolveAgent leaves the seeded identity in place and the header stays stable.
            PagingTestHarness(client: mockClient)
        case .gram:
            // The Gram page over a mock that answers gram.list with a canned owner view. The
            // harness owns the Inbox/Saved binding and its MockTransport-backed client so the
            // per-transport post-failure budget survives SwiftUI re-renders (see GramScreenshotHarness).
            GramScreenshotHarness()
        case .guestAccept:
            // Accept is injected: it returns the mock share without touching the network,
            // then lands on guest home exactly like a live accept.
            if let openGuest {
                mockGuestHome(openGuest)
            } else {
                GuestAcceptView(
                    invite: GuestMockTransport.invite,
                    fingerprint: try? GuestDevice.identity().fingerprint,
                    accept: { bind in try await GuestMockTransport.accepted(bindToAccount: bind) },
                    onAccepted: { access in
                        sharedMachines.add(access)
                        openGuest = access
                    },
                    onCancel: {})
            }
        case .guest:
            // After Leave the in-memory store is empty and the phone is back on onboarding;
            // after Settings › Connect your own machine it is on the machine list, or on the
            // owner's home when one is kept underneath.
            if let access = sharedMachines.machines.first, !mockShareClosed {
                mockGuestHome(access)
            } else {
                mockBehindShare(mockClient)
            }
        case .guestMachine:
            // Three shares on one machine; the store empties as the test removes them. After
            // Settings › Connect your own machine it is on what sits behind the share.
            if let access = sharedMachines.machines.first, !mockShareClosed {
                SharedMachineHomeView(access: access, connect: GuestMockTransport.connection(for:),
                                      onBack: nil, onConnectOwnMachine: { connectOwnMachine() }, onLeave: {})
            } else {
                mockBehindShare(mockClient)
            }
        case .guestPane, .guestPaused, .guestBlocked, .guestOldHost:
            GuestPaneMockHost(
                scenario: mode == .guestPaused ? .paused : mode == .guestBlocked ? .blocked
                    : mode == .guestOldHost ? .oldHost : .running)
        case .chatView:
            ChatViewMockHome()
        case .guestChat:
            GuestPaneMockHost(scenario: .blocked)
        }
    }

    /// What a guest mock shows once its share closes: the owner's home when
    /// `HERDR_MOCK_OWNER_SESSION=1`, else the machine list.
    @ViewBuilder
    private func mockBehindShare(_ client: HerdrClient) -> some View {
        if Self.mockOwnerSession {
            TerminalHomeView(client: client, onDisconnect: {}, onTrustHostKey: { _ in false },
                             livePaneIDs: MockWireFixtures.demoLivePaneIDs)
        } else {
            ConnectView(onConnect: { _ in }, ownerSetupRequested: $ownerSetupRequested)
        }
    }

    /// Guest home over the mock relay: the running scenario, whose agent.list also
    /// carries an agent that was not shared, which the home must not show. Through the
    /// machine home, which holds the Gram inbox (#697).
    private func mockGuestHome(_ access: GuestAccess) -> some View {
        SharedMachineHomeView(access: access, connect: GuestMockTransport.connection(for:),
                              onBack: nil, onConnectOwnMachine: { connectOwnMachine() },
                              onLeave: { openGuest = nil })
    }
    #endif

    /// The saved host's NICKNAME when there is one (falling back to the raw host/IP), so the
    /// lock screen and guest invites read "My Mac" rather than an address. Match the saved
    /// record the SAME way connect-from-saved does (HostEndpoint.parse): `saved.host` may be
    /// "host:port" while `creds.host`/`creds.port` are already parsed apart, so a raw string
    /// compare would miss any host saved with an explicit port.
    private static func hostLabel(for creds: SSHCredentials) -> String {
        let saved = SavedHostsStore.shared.hosts.first { saved in
            guard let ep = HostEndpoint.parse(saved.host) else { return false }
            return ep.host == creds.host && ep.port == creds.port && saved.username == creds.username
        }
        return saved?.label ?? creds.host
    }

    private func startDemo() {
        let newClient = HerdrClient(transport: DemoTransport())
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35)) {
            demoClient = newClient
        }
    }

    private func leaveDemo() {
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35)) {
            demoClient = nil
        }
    }

    private func connect(_ picked: SSHCredentials) {
        // Reopen the herdr session last picked on this machine (#347). If it has stopped
        // since, the home view's session check switches back to the default one.
        var creds = picked
        if creds.session == nil { creds.session = SessionChoice.remembered(for: creds) }
        let newTransport = CitadelTransport(credentials: creds, hostKeyPolicy: pins)
        let newClient = HerdrClient(transport: newTransport, contentCache: AppContentCache.scope(for: creds))
        sessionCache = SessionSwitchCache()   // another machine's sessions must not seed this one
        credentials = creds
        transport = newTransport
        client = newClient
        // Bring up the session Live Activity (#90) in a "connecting" state; the home
        // view's onChange pushes real agent status the moment the first list arrives.
        LiveActivityController.shared.start(hostLabel: Self.hostLabel(for: creds), state: LiveActivityController.connecting)
        // Typing-latency diagnostics (Settings > Typing latency) label this machine by its
        // nickname, and join the transport's address-keyed route counts to that name.
        TypingLatencyContext.shared.connected(host: creds.host, label: Self.hostLabel(for: creds))
        // PRE-WARM: start the SSH handshake + first agent fetch the instant Connect
        // is tapped, so it overlaps the ConnectView→TerminalHomeView transition
        // instead of following it. The transport dedups concurrent connects, so this
        // and the home view's own load() coalesce into ONE session — no double
        // connect. Result is discarded; the view re-fetches (and reuses the warm
        // connection). Best-effort: a failure here surfaces normally in load().
        //
        // #377: the same fetch also decides WHEN the Agents screen appears. The machine list
        // stays up (its row reads "Connecting…") until this first list arrives or fails, or
        // 10 s pass, so the Agents screen slides in already filled. A failure still reveals
        // it: the error and host-key recovery live there.
        homeShown = false
        connectGeneration += 1
        let generation = connectGeneration
        // The fetch is an unstructured task that is only AWAITED, never cancelled: the home
        // view's own load() coalesces onto the same connection, so cancelling it when the cap
        // wins would tear down the attempt the Agents screen is about to use.
        //
        // Two independent triggers race to one guarded reveal. NOT a task group: a group
        // awaits every child before it returns, and `warm.value` ignores cancellation, so the
        // cap could never end the wait before the fetch did (#384).
        let warm = Task { _ = try? await newClient.agentList() }
        Task { @MainActor in
            await warm.value
            revealHome(generation: generation)
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            revealHome(generation: generation)
        }
        // Slow-network fix 4: with this machine's last agent list on disk there is nothing
        // to wait for. The Agents screen slides in at once, painted from it, and the fetch
        // above refreshes it behind the "Updating" mark.
        if newClient.contentCache?.hasAgents() == true { revealHome(generation: generation) }
        registerPush(with: newClient, credentials: creds)   // re-send a cached token to the freshly-connected server
        registerActivityPush(with: newClient)   // and any existing Live Activity token (reclaimed activity)
        // Request the notification permission PROMPT here — push can now actually deliver: the build
        // carries the aps-environment entitlement AND the server runs the 2c APNs sender. This is the
        // call the 2b scaffolding deferred: 2b left it out on purpose (iOS grants alert authorization
        // exactly once per install, and prompting while the stack was dormant — no entitlement, no
        // server RPC — would have burned that one-shot grant on a capability that could not deliver, so
        // a "Don't Allow" tap would permanently opt the user out even after push went live). Now that
        // both exist it is safe: requestAuthorizationIfWanted only prompts when a notify.* category is
        // enabled and no screenshot/UITest mock is active, and a later call just returns the existing
        // status silently. On grant it registers for remote notifications; the token reaches the server
        // via AppDelegate.didRegisterForRemoteNotificationsWithDeviceToken → registerPush.
        AppDelegate.requestAuthorizationIfWanted()
    }

    /// Shows the Agents screen for connect attempt `generation` (#377): the first of "first
    /// list arrived or failed" and "10 s passed" wins; the later one, or one from a superseded
    /// attempt, does nothing.
    private func revealHome(generation: Int) {
        guard generation == connectGeneration, client != nil, !homeShown else { return }
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35)) {
            homeShown = true
        }
    }

    /// Single lifecycle recovery owner for foreground return and network-path changes.
    /// Marks request channels suspect and triggers ONE transport liveness probe; only
    /// notifies mounted panes to reset `PaneInputChannel` when the probe actually drops
    /// a dead/half-open SSH connection (never prematurely killing a healthy channel or
    /// reopening against an old dead client).
    private func recoverTransportAfterLifecycleChange() {
        guard let activeTransport = transport, transportRecoveryTask == nil else { return }
        transportRecoveryToken += 1
        let token = transportRecoveryToken
        transportRecoveryTask = Task { @MainActor in
            defer {
                if transportRecoveryToken == token {
                    transportRecoveryTask = nil
                }
            }
            await activeTransport.markRequestChannelsSuspect()
            let dropped = await activeTransport.probeConnectionIfNeeded()
            guard !Task.isCancelled, dropped, transport === activeTransport else { return }
            NotificationCenter.default.post(name: .herdrTransportDropped, object: nil)
        }
    }

    private func disconnect() {
        transportRecoveryToken += 1
        transportRecoveryTask?.cancel()
        transportRecoveryTask = nil
        // Unregister the Live Activity token, THEN close the transport — in ONE task so the
        // unregister reaches the server over the still-open connection before close tears it down.
        // Independent tasks would race, and close winning would strand the registration
        // server-side. Capture token + client before we drop them below.
        let closing = transport
        let activityToken = liveActivity.pushToken
        let liveClient = client
        Task {
            if let token = activityToken, let liveClient {
                try? await liveClient.unregisterActivity(token: token)
            }
            await closing?.close()
        }
        client = nil
        transport = nil
        credentials = nil
        sessionCache = SessionSwitchCache()
        LiveActivityController.shared.end()   // tear down the #90 Live Activity with the session
        // Downloaded gram files are readable without a connection, so they must not
        // survive the session that fetched them.
        GramView.Downloads.invalidate()
        // And the downloads still running end with it (#574: they outlive the Gram page,
        // not the connection). After the epoch bump, so one landing now is refused.
        gramDownloads.cancelAll()
    }

    /// Drops and re-establishes the connection with the RETAINED credentials —
    /// the transport is rebuilt and `session` bumped so the home view re-loads.
    /// Distinct from disconnect(): the user stays connected, they do not fall back
    /// to re-entering host/key. No pin change, so the existing pin still guards.
    private func reconnect() {
        guard let creds = credentials else { return }
        transportRecoveryToken += 1
        transportRecoveryTask?.cancel()
        transportRecoveryTask = nil
        let closing = transport
        Task { await closing?.close() }
        // The running Gram downloads ride the closed transport: end them, so the page
        // offers a fresh open on the new connection instead of a ring that only fails.
        gramDownloads.cancelAll()
        let newTransport = CitadelTransport(credentials: creds, hostKeyPolicy: pins)
        let newClient = HerdrClient(transport: newTransport, contentCache: AppContentCache.scope(for: creds))
        transport = newTransport
        client = newClient
        session += 1
        registerPush(with: newClient, credentials: creds)   // the reconnect built a fresh client actor — re-register the token with it
        registerActivityPush(with: newClient)   // re-register the Live Activity token with the fresh client too
    }

    /// Moves the app to another herdr session on the same machine (#347): each session is
    /// its own herdr server, so this is a reconnect with the new session, which rebuilds
    /// the client and remounts the home (agents, terminals, Gram) for that server.
    /// nil is the default session. Remembered per machine for the next connect.
    private func switchSession(to name: String?) {
        guard var creds = credentials, let current = transport else { return }
        let next = (name == "default") ? nil : name
        guard creds.session != next else { return }
        creds.session = next
        credentials = creds
        SessionChoice.remember(next, for: creds)
        // Same machine, same SSH connection (#386): only the herdr session changes, so
        // there is no handshake to pay. A NEW client on a transport scoped to the new
        // session, rather than retargeting the old one, so nothing the previous
        // session's screens still send can reach the same pane id in this one. The
        // old transport is not closed: it shares the connection.
        let scoped = current.forSession(next)
        let newClient = HerdrClient(transport: scoped, contentCache: AppContentCache.scope(for: creds))
        transport = scoped
        client = newClient
        session += 1
        // Another herdr server, whose message ids are not these: the downloads go too.
        gramDownloads.cancelAll()
        registerPush(with: newClient, credentials: creds)      // each session is its own herdr server
        registerActivityPush(with: newClient)
    }

    /// A verified key rotation: pin the EXACT fingerprint the user verified out
    /// of band (from the rejection), then reconnect. Because the pin is bound to
    /// that fingerprint before reconnecting, a substituted key during the
    /// reconnect is rejected — there is no re-TOFU window. Bumping `session`
    /// recreates the home view so its load re-runs.
    /// Returns false (without reconnecting) if the verified key could not be
    /// persisted — reconnecting then would reopen a first-contact TOFU window.
    private func trustAndReconnect(_ creds: SSHCredentials, fingerprint: String) -> Bool {
        guard pins.pin(host: creds.host, port: creds.port, fingerprint: fingerprint) else { return false }
        reconnect()   // pin bound above; the reconnect reuses `pins`, so the just-verified key is trusted
        return true
    }
}

/// Setup facts shown on more than one screen.
///
/// One definition, because the first-run screen and the post-failure guidance must not
/// drift apart — a reader who follows one and then the other has to be given the same
/// command both times.
enum HerdrSetup {
    /// Installs the fork on the machine.
    ///
    /// ONE LINE ON PURPOSE. This was four chained commands that wrapped onto four
    /// lines in the first-run card — a wall of text as the very first thing a new
    /// user is asked to do. The script selects the matching prebuilt fork release,
    /// verifies its SHA-256 checksum, and installs it under `~/.local/bin`, so the
    /// reader does not need a source checkout, Rust, Cargo, or Zig.
    ///
    /// It points at the FORK, not `herdr.dev/install.sh`: upstream's installer
    /// produces a herdr with no `api-bridge`, which this app cannot drive.
    static let installCommand =
        "curl -fsSL https://herdrup.app/install.sh | sh"
    /// Prints a pairing code on any computer with SSH; ordinary herdr has no pair command.
    static let pairCommand = "curl -fsSL https://herdrup.app/pair | sh"
    static let saveQRCommand = pairCommand + " -s -- --qr-file ~/Desktop/herdr-pair.svg"
    /// Starts herdr (and its server, which keeps running after the window closes).
    static let startCommand = "herdr"
    /// Stops the running server so the next `startCommand` runs the installed version.
    /// It closes the agents and terminals running in herdr.
    static let stopServerCommand = "herdr server stop"

    static let tailscalePrerequisite =
        "Tailscale is connected on this iPhone and your computer."
    static let sshPrerequisite =
        "SSH is enabled on the computer. On Mac, turn on Remote Login."
}

/// #377: a machine row's press feedback. It fills `surfaceRaised` while pressed, like an
/// inset-group row, and stays filled (`held`) while that machine is connecting.
private struct ConnectRowButtonStyle: ButtonStyle {
    var held: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(ConnectRowPressLook(pressed: configuration.isPressed, held: held))
    }
}

private struct ConnectRowPressLook: ViewModifier {
    let pressed: Bool
    let held: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background(pressed || held ? Palette.surfaceRaised : Color.clear)
            .scaleEffect(pressed && !held && !reduceMotion && AppMotion.allowed ? 0.985 : 1)
            .animation(AppMotion.press(reduceMotion: reduceMotion), value: pressed || held)
    }
}

/// The connect screen: a manager of saved machines. Tap a host to connect (one tap);
/// "Add host" and hold-to-Edit open the HostEditor sheet. Constructing the transport
/// does not connect — the first request does — so this never blocks on the network.
struct ConnectView: View {
    var onConnect: (SSHCredentials) -> Void
    /// Opens the home of a machine someone shared with this phone.
    var onOpenShared: (GuestAccess) -> Void = { _ in }
    /// Opens the self-contained offline demo without touching saved hosts or the network.
    var onTryDemo: (() -> Void)? = nil
    /// #377: the machine being connected to while the list is still on screen. Its row reads
    /// "Connecting…" with a spinner, and the other machine rows stop taking taps.
    var connecting: SSHCredentials? = nil
    /// Set when a guest's Settings asked for "Connect your own machine": the list opens that
    /// setup once and clears the request.
    var ownerSetupRequested: Binding<Bool>? = nil

    @ObservedObject private var savedHosts = SavedHostsStore.shared
    @ObservedObject private var sharedMachines = SharedMachinesStore.shared
    /// The invite-code scanner (guest access, #312), and what it read: handed to the
    /// router once the sheet is gone, so the Accept cover never races its dismissal.
    @State private var showingInviteScan = false
    @State private var scannedInvite: GuestInvite?
    /// The add/edit sheet target; nil = closed.
    @State private var editorTarget: HostEditorTarget?
    @State private var showingOwnerSetup = false
    /// Settings › HerdrUp account, opened from the account avatar (#698 host-status proposal 1)
    /// or when tapping a machine that holds only unopened account shares while signed out.
    @State private var showingAccount = false
    /// Machine tapped while signed out whose unopened account shares should open once sign-in settles.
    @State private var pendingSignInGroup: SharedMachineGroup.Identity?
    /// The shared machine whose account shares are being opened on this device, why some
    /// couldn't be, and the machine to open once that is read (when another share on it did).
    @State private var openingShared: SharedMachineGroup.Identity?
    @State private var openSharedError: String?
    @State private var openAfterError: GuestAccess?
    /// Pair from another device (option B): the signed-in account, this device's request and
    /// what it brought, and "Pair this device" with the choice made in it (run once it closed).
    @ObservedObject private var herdrupAccount = HerdrUpAccount.shared
    @ObservedObject private var devicePairing = DevicePairing.shared
    @State private var showingPairSheet = false
    @State private var pairChoice: PairChoice?
    @State private var showingConnectSheet = false
    @State private var connectChoice: ConnectChoice?
    @State private var showingInviteChoiceSheet = false
    @State private var pendingInviteScanFromChoice = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum PairChoice { case approve, qr }
    private enum ConnectChoice { case scan, addHost }

    private var isFirstRunEmpty: Bool {
        savedHosts.hosts.isEmpty
            && sharedMachines.isEmpty
            && pairedEntries.isEmpty
            && fromAccountHosts.isEmpty
            && devicePairing.phase == .idle
    }

    var body: some View {
        ZStack {
            Palette.ground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    header
                    if isFirstRunEmpty {
                        VStack(spacing: 12) {
                            connectComputerButton
                            if let onTryDemo {
                                tryDemoButton(action: onTryDemo)
                            }
                            haveInviteButton
                        }
                        .padding(.top, 12)
                    } else {
                        if devicePairing.phase != .idle {
                            pairCardSection
                                .transition(AppMotion.opacityTransition)
                        }
                        if !pairedEntries.isEmpty {
                            pairedSection
                                .transition(AppMotion.opacityTransition)
                        }
                        if !fromAccountHosts.isEmpty {
                            fromAccountSection
                                .transition(AppMotion.opacityTransition)
                        }
                        if !savedList.isEmpty {
                            savedHostsSection
                                .transition(AppMotion.opacityTransition)
                        }
                        if sharedMachines.isEmpty {
                            if savedHosts.hosts.isEmpty {
                                emptyState
                                    .transition(AppMotion.opacityTransition)
                            }
                            scanButton
                            addHostButton
                        } else {
                            sharedSection
                                .transition(AppMotion.opacityTransition)
                            DisclosureGroup("Connect your own machine", isExpanded: $showingOwnerSetup) {
                                VStack(spacing: 18) {
                                    emptyState
                                    scanButton
                                    addHostButton
                                }
                                .padding(.top, 12)
                            }
                            .foregroundStyle(Palette.text)
                            .accessibilityIdentifier("owner-setup-disclosure")
                        }
                        // Someone shared an agent: their invite, as a QR code or a link.
                        inviteButtons
                    }
                }
                .animation(AppMotion.fade(reduceMotion: reduceMotion), value: savedHosts.hosts.map(\.id))
                .animation(AppMotion.fade(reduceMotion: reduceMotion), value: sharedMachines.groups.map(\.id))
                .animation(AppMotion.fade(reduceMotion: reduceMotion), value: devicePairing.phase)
                .padding(22)
                // Cap + center the column on iPad/macOS so the host list doesn't
                // stretch edge to edge; inert on iPhone (narrower than the cap).
                .readableColumn()
            }
        }
        .onAppear {
            guard let ownerSetupRequested, ownerSetupRequested.wrappedValue else { return }
            ownerSetupRequested.wrappedValue = false
            showingOwnerSetup = true
        }
        // Add / edit a host. Save & Connect (add) hands credentials up via onConnect.
        .sheet(item: $editorTarget) { target in
            HostEditor(target: target, store: savedHosts) { creds in
                editorTarget = nil
                onConnect(creds)
            }
        }
        .sheet(isPresented: $showingAccount, onDismiss: { pendingSignInGroup = nil }) {
            HerdrUpAccountSheet { showingAccount = false }
        }
        .onChange(of: herdrupAccount.sessionReady) { _, ready in
            guard ready, herdrupAccount.notice == nil, let groupID = pendingSignInGroup else { return }
            pendingSignInGroup = nil
            showingAccount = false
            if let group = sharedMachines.groups.first(where: { $0.id == groupID }) {
                openShared(group)
            }
        }
        .sheet(isPresented: $showingConnectSheet, onDismiss: {
            switch connectChoice {
            case .scan?: PairingRouter.shared.scan()
            case .addHost?: editorTarget = .add
            case nil: break
            }
            connectChoice = nil
        }) {
            NavigationStack {
                ZStack {
                    Palette.ground.ignoresSafeArea()
                    ScrollView {
                        VStack(spacing: 18) {
                            emptyState
                            Button {
                                connectChoice = .scan
                                showingConnectSheet = false
                            } label: {
                                scanButtonLabel
                            }
                            .buttonStyle(.plain)
                            Button {
                                connectChoice = .addHost
                                showingConnectSheet = false
                            } label: {
                                addHostButtonLabel
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(22)
                        .readableColumn()
                    }
                }
                .navigationTitle("Connect your computer")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { showingConnectSheet = false }
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showingInviteChoiceSheet, onDismiss: {
            guard pendingInviteScanFromChoice else { return }
            pendingInviteScanFromChoice = false
            showingInviteScan = true
        }) {
            NavigationStack {
                ZStack {
                    Palette.ground.ignoresSafeArea()
                    VStack(spacing: 12) {
                        Button {
                            pendingInviteScanFromChoice = true
                            showingInviteChoiceSheet = false
                        } label: {
                            scanInviteButtonLabel
                        }
                        .buttonStyle(.plain)
                        PasteButton(payloadType: String.self) { items in
                            Task { @MainActor in
                                showingInviteChoiceSheet = false
                                if let text = items.first { GuestInviteRouter.shared.open(text) }
                            }
                        }
                        .labelStyle(.titleAndIcon)
                        .tint(Palette.surfaceRaised)
                        .buttonBorderShape(.capsule)
                        .controlSize(.regular)
                        .accessibilityLabel("Paste invite link")
                        Spacer(minLength: 0)
                    }
                    .padding(22)
                    .readableColumn()
                }
                .navigationTitle("Open an invite")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { showingInviteChoiceSheet = false }
                    }
                }
            }
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
            .preferredColorScheme(.dark)
        }
        // "Pair this device": what was chosen runs once the sheet is gone (the QR scanner is
        // the root's sheet).
        .sheet(isPresented: $showingPairSheet, onDismiss: {
            switch pairChoice {
            case .approve?: devicePairing.ask()
            case .qr?: PairingRouter.shared.scan()
            case nil: break
            }
            pairChoice = nil
        }) {
            PairThisDeviceSheet(hasPasswordMachine: fromAccountHosts.contains { $0.auth == .password },
                                approveAvailable: devicePairing.available,
                                onApprove: { pairChoice = .approve; showingPairSheet = false },
                                onQR: { pairChoice = .qr; showingPairSheet = false },
                                onCancel: { showingPairSheet = false })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingInviteScan, onDismiss: {
            guard let invite = scannedInvite else { return }
            scannedInvite = nil
            GuestInviteRouter.shared.pending = PendingGuestInvite(invite: invite)
        }) {
            GuestInviteScanSheet { scannedInvite = $0 }
        }
        .alert("Couldn't open this share", isPresented: Binding(
            get: { openSharedError != nil },
            set: { if !$0 { openSharedError = nil } }
        )) {
            Button("OK", role: .cancel) {
                if let access = openAfterError {
                    openAfterError = nil
                    onOpenShared(access)
                }
            }
        } message: {
            Text(openSharedError ?? "")
        }
    }

    /// Machines other people shared, one row per machine: each opens its guest home over the
    /// relay. Shares from the HerdrUp account that this device hasn't opened list the same
    /// way, and open with nothing to accept (#700).
    private var sharedSection: some View {
        let groups = sharedMachines.groups
        return VStack(alignment: .leading, spacing: 8) {
            connectSectionLabel("SHARED WITH YOU")
            VStack(spacing: 0) {
                ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                    if index > 0 { connectRowDivider }
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        openShared(group)
                    } label: {
                        connectRow(icon: "person.2", title: group.machineLabel,
                                   subtitle: "\(group.agentNames.joined(separator: ", ")) · shared by \(group.ownerName)",
                                   connecting: openingShared == group.id)
                    }
                    .buttonStyle(ConnectRowButtonStyle(held: openingShared == group.id))
                    .disabled(connecting != nil || openingShared != nil)
                    .accessibilityIdentifier("shared-machine-row")
                }
            }
            .settingsGroup(outline: true)
        }
    }

    /// A machine this device holds opens at once; one with account shares not opened here
    /// opens them first (a hello with the account's statement), its row reading
    /// "Connecting…" meanwhile. A share that couldn't be opened is named, before the machine
    /// opens with the others.
    private func openShared(_ group: SharedMachineGroup) {
        if !herdrupAccount.signedIn {
            if let access = group.accesses.first {
                onOpenShared(access)
            } else {
                pendingSignInGroup = group.id
                showingAccount = true
            }
            return
        }
        guard group.synced.isEmpty, let access = group.accesses.first else {
            openingShared = group.id
            Task {
                let opened = await sharedMachines.open(group)
                openingShared = nil
                if opened.failures.isEmpty {
                    if let access = opened.access { onOpenShared(access) }
                    return
                }
                let reasons = opened.failures.map { GuestDevice.describe($0.error, machine: group.machineLabel) }
                if opened.failures.count == 1, opened.access == nil {
                    openSharedError = reasons[0]
                } else {
                    openSharedError = zip(opened.failures, reasons).map { "\($0.share.displayTitle): \($1)" }
                        .joined(separator: "\n")
                }
                openAfterError = opened.access
            }
            return
        }
        onOpenShared(access)
    }

    // MARK: #374 inset groups (the Settings look of #357)

    // Native UI type on the host picker; retain the app's text-size preference.
    private func connectFont(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size * Typography.scale, weight: weight)
    }

    /// A section label above a group: today's uppercase label, inset 18 pt to line up with the
    /// rows' leading glyph (as Settings' labels do), no rule.
    private func connectSectionLabel(_ text: String) -> some View {
        Text(text).font(connectFont(12, .semibold)).tracking(1.4).foregroundStyle(Palette.textDim)
            .padding(.horizontal, 18)
    }

    /// One machine row inside a group: plain glyph, name over the second line, chevron.
    private func connectRow(icon: String, title: String, subtitle: String,
                            connecting: Bool = false) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .regular)).foregroundStyle(Palette.textDim)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(connectFont(17)).foregroundStyle(Palette.text).lineLimit(1)
                // #377: while this machine connects, the second line says so.
                Text(connecting ? "Connecting…" : subtitle)
                    .font(connectFont(14))
                    .foregroundStyle(connecting ? Palette.text : Palette.textDim).lineLimit(1)
                    .contentTransition(AppMotion.allowed ? .opacity : .identity)
            }
            Spacer(minLength: 8)
            ZStack {
                if connecting {
                    Spinner(diameter: 14, lineWidth: 1.75).foregroundStyle(Palette.text)
                        .transition(AppMotion.opacityTransition)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.textFaint)
                        .transition(AppMotion.opacityTransition)
                }
            }
            .frame(width: 20)
        }
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: connecting)
        .padding(.horizontal, 18).padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// The saved machine `connecting` points at: same host, port and user.
    private func isConnecting(_ saved: SavedHost) -> Bool {
        guard let connecting, let ep = HostEndpoint.parse(saved.host) else { return false }
        return ep.host == connecting.host && ep.port == connecting.port && saved.username == connecting.username
    }

    /// Between rows of a group; starts where the row text starts (18 + 22 + 14).
    private var connectRowDivider: some View {
        Rectangle().fill(Palette.hairlineQuiet).frame(height: 1).padding(.leading, 54)
    }

    private var connectComputerButton: some View {
        Button { showingConnectSheet = true } label: {
            Text("Connect your computer")
                .font(connectFont(16, .semibold))
                .foregroundStyle(Palette.ground)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(Palette.text, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("connect-your-computer")
    }

    private func tryDemoButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("Try the demo")
                .font(connectFont(15, .semibold))
                .foregroundStyle(Palette.text)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(Palette.surface, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("try-demo")
    }

    private var haveInviteButton: some View {
        Button { showingInviteChoiceSheet = true } label: {
            Text("I have an invite")
                .font(connectFont(14, .medium))
                .foregroundStyle(Palette.textDim)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("have-invite-link")
    }

    private var scanInviteButtonLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "qrcode.viewfinder").font(.system(size: 15, weight: .semibold))
            Text("Scan invite").font(connectFont(15, .semibold))
        }
        .foregroundStyle(Palette.text)
        .frame(maxWidth: .infinity, minHeight: 50)
        .background(Palette.surface, in: Capsule())
    }

    /// Someone shared an agent: scan their invite QR, or paste the link. Scan is a
    /// full-width button like Add host so it is easy to find; Paste is the smaller
    /// fallback. The system PasteButton reads the clipboard only when tapped, so there
    /// is no "Allow Paste" prompt (see HostEditor).
    private var inviteButtons: some View {
        VStack(spacing: 10) {
            Button { showingInviteScan = true } label: {
                scanInviteButtonLabel
            }
            .buttonStyle(.plain)
            PasteButton(payloadType: String.self) { items in
                Task { @MainActor in
                    if let text = items.first { GuestInviteRouter.shared.open(text) }
                }
            }
            .labelStyle(.titleAndIcon)
            .tint(Palette.surfaceRaised)
            .buttonBorderShape(.capsule)
            .controlSize(.regular)
            .accessibilityLabel("Paste invite link")
        }
    }

    private var scanButtonLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "qrcode.viewfinder").font(.system(size: 16, weight: .semibold))
            Text("Scan pairing code").font(connectFont(16, .semibold))
        }
        .foregroundStyle(Palette.ground)
        .frame(maxWidth: .infinity, minHeight: 50)
        .background(Palette.text, in: Capsule())
    }

    private var scanButton: some View {
        Button { PairingRouter.shared.scan() } label: {
            scanButtonLabel
        }
        .buttonStyle(.plain)
    }

    // Identity header (#374): the app logo (the Lamb) above a large left-aligned name and one
    // line of intent. The icon carries its own dark ground, so it reads as the app mark.
    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The logo row: the app mark, and on its trailing edge the HerdrUp account avatar,
            // vertically centred with it. Nothing else on the screen moves.
            HStack(alignment: .center, spacing: 0) {
                Image("AppLogo")
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .accessibilityHidden(true)
                Spacer(minLength: 12)
                AccountAvatarButton { showingAccount = true }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("herdrup")
                    .font(connectFont(34, .bold))
                    .foregroundStyle(Palette.text)
                    .accessibilityAddTraits(.isHeader)
                Text(sharedMachines.isEmpty ? "See and steer the coding agents on your computer" : "your shared agents")
                    .font(connectFont(16))
                    .foregroundStyle(Palette.textDim)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    /// The first screen a new user sees when no machines are saved yet: prerequisites and the
    /// commands to install, pair, and start herdr.
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                Text("BEFORE PAIRING")
                    .font(connectFont(12, .semibold)).tracking(1.1)
                    .foregroundStyle(Palette.textDim)
                prerequisiteRow(
                    HerdrSetup.tailscalePrerequisite,
                    systemImage: "network",
                    identifier: "pairing-prerequisite-tailscale")
                prerequisiteRow(
                    HerdrSetup.sshPrerequisite,
                    systemImage: "lock.open",
                    identifier: "pairing-prerequisite-ssh")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.vertical, 14)
            .settingsGroup(outline: true)

            Text("Then, on your computer, run:")
                .font(connectFont(13)).foregroundStyle(Palette.textDim)

            VStack(spacing: 8) {
                CopyableCommand(command: HerdrSetup.installCommand)
                Text("then").font(connectFont(12)).foregroundStyle(Palette.textDim)
                CopyableCommand(command: HerdrSetup.pairCommand)
                Text("scan the code it prints, then start herdr").font(connectFont(12))
                    .foregroundStyle(Palette.textDim)
                CopyableCommand(command: HerdrSetup.startCommand)
            }

            // Pairing only authorises this phone; it doesn't start herdr. Without a running
            // herdr the app connects to a machine with nothing to talk to.
            Text("herdr stays running after you close the terminal.")
                .font(connectFont(13)).foregroundStyle(Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
    }

    private func prerequisiteRow(_ text: String, systemImage: String, identifier: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.textFaint)
                .frame(width: 15)
            Text(text)
                .font(connectFont(12.5))
                .foregroundStyle(Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    private var addHostButtonLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "plus").font(.system(size: 15, weight: .semibold))
            Text("Add host").font(connectFont(15, .semibold))
        }
        .foregroundStyle(Palette.text)
        .frame(maxWidth: .infinity, minHeight: 50)
        .background(Palette.surface, in: Capsule())
    }

    private var addHostButton: some View {
        Button { editorTarget = .add } label: {
            addHostButtonLabel
        }
        .buttonStyle(.plain)
    }

    // MARK: Pair from another device

    /// Machines the account brought with no key or password here, while signed in: each
    /// offers "Pair this device".
    private var fromAccountHosts: [SavedHost] {
        guard herdrupAccount.signedIn else { return [] }
        let paired = Set(devicePairing.paired.map(\.id))
        return savedHosts.hosts.filter { saved in
            guard !paired.contains(saved.id) else { return false }
            if case .missingSecret = savedHosts.connection(for: saved) { return true }
            return false
        }
    }

    /// The machines another device paired this one with, in the order it sent them.
    private var pairedEntries: [(DevicePairing.Paired, SavedHost)] {
        devicePairing.paired.compactMap { entry in
            savedHosts.hosts.first { $0.id == entry.id }.map { (entry, $0) }
        }
    }

    /// SAVED: every other machine.
    private var savedList: [SavedHost] {
        let elsewhere = Set(fromAccountHosts.map(\.id)).union(devicePairing.paired.map(\.id))
        return savedHosts.hosts.filter { !elsewhere.contains($0.id) }
    }

    private var pairCardSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            connectSectionLabel("PAIR THIS \(HerdrUpAccount.deviceKind.uppercased())")
            PairThisDeviceCard(pairing: devicePairing) { PairingRouter.shared.scan() }
        }
    }

    private var pairedSection: some View {
        let entries = pairedEntries
        let away = entries.filter { $0.0.reach == .unreachable }
        return VStack(alignment: .leading, spacing: 8) {
            connectSectionLabel("PAIRED BY \((devicePairing.approverName ?? "another device").uppercased())")
            VStack(spacing: 0) {
                ForEach(Array(entries.enumerated()), id: \.offset) { index, item in
                    if index > 0 { connectRowDivider }
                    pairedRow(item.0, item.1)
                }
            }
            .settingsGroup(outline: true)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("paired-by-section")
            if !away.isEmpty {
                Text("\(PairApprovalSheet.list(away.map { $0.0.label })) \(away.count == 1 ? "is" : "are") on another network. Join it, then open the machine.")
                    .font(connectFont(12.5)).foregroundStyle(Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 18)
            }
        }
    }

    @ViewBuilder
    private func pairedRow(_ entry: DevicePairing.Paired, _ saved: SavedHost) -> some View {
        if entry.reach == .unreachable {
            HStack(spacing: 14) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 19)).foregroundStyle(Palette.textFaint)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(saved.label).font(connectFont(17)).foregroundStyle(Palette.textFaint).lineLimit(1)
                    Text("Join its network to connect").font(connectFont(14)).foregroundStyle(Palette.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("paired-machine-\(saved.label)")
                Spacer(minLength: 8)
                Button("Pair with a code") { PairingRouter.shared.scan() }
                    .buttonStyle(.capsule(.secondary))
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityIdentifier("paired-use-herdr-pair-\(saved.label)")
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
        } else {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                tapSavedHost(saved)
            } label: {
                connectRow(icon: "desktopcomputer", title: saved.label,
                           subtitle: entry.reach == .checking ? "Checking…" : "\(saved.username)@\(saved.host)",
                           connecting: isConnecting(saved))
            }
            .buttonStyle(ConnectRowButtonStyle(held: isConnecting(saved)))
            .disabled(connecting != nil)
            .accessibilityIdentifier("paired-machine-\(saved.label)")
        }
    }

    private var fromAccountSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            connectSectionLabel("FROM YOUR ACCOUNT")
            VStack(spacing: 0) {
                ForEach(Array(fromAccountHosts.enumerated()), id: \.element.id) { index, saved in
                    if index > 0 { connectRowDivider }
                    fromAccountRow(saved)
                }
            }
            .settingsGroup(outline: true)
        }
    }

    /// A machine with no key here: the row opens Reconnect (type the key or password), the
    /// capsule pairs this device. The capsule's label stays "Pair this device", without the
    /// machine's name, so the row is the one element that names it.
    private func fromAccountRow(_ saved: SavedHost) -> some View {
        HStack(spacing: 10) {
            Button {
                tapSavedHost(saved)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(saved.label).font(connectFont(17)).foregroundStyle(Palette.text).lineLimit(1)
                    Text(devicePairing.failure(for: saved) ?? "\(saved.username)@\(saved.host) · synced from your account")
                        .font(connectFont(14)).foregroundStyle(Palette.textDim).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .stableContextMenu {
                StableMenuItem("Edit", systemImage: "pencil") { editorTarget = .missingSecret(saved) }
                StableMenuItem("Remove", systemImage: "trash", role: .destructive) { savedHosts.delete(saved) }
            }
            Button("Pair this device") { showingPairSheet = true }
                .buttonStyle(.capsule(.secondary))
                .disabled(devicePairing.active)
                .accessibilityIdentifier("pair-this-device-\(saved.label)")
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
    }

    private var savedHostsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            connectSectionLabel("SAVED")
            VStack(spacing: 0) {
                ForEach(Array(savedList.enumerated()), id: \.element.id) { index, saved in
                    if index > 0 { connectRowDivider }
                    savedHostRow(saved)
                }
            }
            .settingsGroup(outline: true)
        }
    }

    private func savedHostRow(_ saved: SavedHost) -> some View {
        let busy = isConnecting(saved)
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            tapSavedHost(saved)
        } label: {
            connectRow(icon: "desktopcomputer", title: saved.label, subtitle: secondaryLine(saved),
                       connecting: busy)
        }
        .buttonStyle(ConnectRowButtonStyle(held: busy))
        .disabled(connecting != nil)
        .accessibilityValue(busy ? "Connecting" : "")
        // Hold to manage: Edit opens the editor pre-filled (as Reconnect when the secret is
        // not on this phone, so it never claims one is saved); Remove drops it. Never
        // rebuilt while open (see StableContextMenu.swift).
        .stableContextMenu {
            StableMenuItem("Edit", systemImage: "pencil") {
                editorTarget = savedHosts.secret(for: saved) == nil ? .missingSecret(saved) : .edit(saved)
            }
            StableMenuItem("Remove", systemImage: "trash", role: .destructive) { savedHosts.delete(saved) }
        }
    }

    /// The secondary line: with a nickname, show `user@host`; without, just the user
    /// (the host is already the row's title, so it isn't repeated).
    private func secondaryLine(_ saved: SavedHost) -> String {
        let hasNickname = (saved.nickname?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        return hasNickname ? "\(saved.username)@\(saved.host)" : saved.username
    }

    /// One-tap connect from a saved host. If the secret is not on this device, open the
    /// editor in reconnect mode, which says so and asks for it, rather than a silent dead tap.
    private func tapSavedHost(_ saved: SavedHost) {
        switch savedHosts.connection(for: saved) {
        case .ready(let creds): onConnect(creds)
        case .unparseableHost: editorTarget = .edit(saved)
        case .missingSecret: editorTarget = .missingSecret(saved)
        }
    }
}

/// A remote folder browser over `fs.list_dir`, for choosing an agent's working directory. Lists the
/// current directory's SUBFOLDERS (files are hidden — a cwd is a folder), tap to descend, ".." to go
/// up, "Use this folder" to pick the resolved path. Degrades with a clear message on a daemon that
/// lacks the method — the caller's manual path field stays available.
struct FolderBrowser: View {
    let client: HerdrClient
    let initialPath: String?
    let onPick: (String) -> Void

    private enum NavDirection { case none, deeper, up }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var path = ""
    @State private var dirs: [String] = []
    @State private var loading = true
    @State private var error: String?
    @State private var navDirection: NavDirection = .none
    @State private var pathVersion = 0

    var body: some View {
        NavigationStack {
            ZStack {
                Palette.ground.ignoresSafeArea()
                VStack(spacing: 0) {
                    Text(path.isEmpty ? "…" : path)
                        .font(Typography.machine(13)).foregroundStyle(Palette.textDim)
                        .lineLimit(1).truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                    Divider().overlay(Palette.hairlineQuiet)
                    content
                        .clipped()
                    Button("Use this folder") { onPick(path); dismiss() }
                        .buttonStyle(.capsule(.filled, .large, fullWidth: true))
                        .disabled(loading || error != nil || path.isEmpty)
                        .padding(16)
                }
            }
            .navigationTitle("Choose folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.foregroundStyle(Palette.textDim)
                }
            }
            .task { await load(initialPath, direction: .none) }
        }
    }

    private var listTransition: AnyTransition {
        switch navDirection {
        case .none: return AppMotion.opacityTransition
        case .deeper: return AppMotion.drillTransition(forward: true, reduceMotion: reduceMotion)
        case .up: return AppMotion.drillTransition(forward: false, reduceMotion: reduceMotion)
        }
    }

    @ViewBuilder
    private var content: some View {
        ZStack {
            if loading {
                FolderRowsSkeleton()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .transition(AppMotion.opacityTransition)
            } else if let error {
                VStack(spacing: 8) {
                    FieldErrorLine(error)
                    Text("Type a path in the folder field instead.")
                        .font(Typography.app(12)).foregroundStyle(Palette.textFaint)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding(24)
                .transition(AppMotion.opacityTransition)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        if path != "/" {
                            folderRow(icon: "arrow.up", label: "..") {
                                Task { await load(parent(of: path), direction: .up) }
                            }
                            divider
                        }
                        ForEach(dirs, id: \.self) { name in
                            folderRow(icon: "folder", label: name) {
                                Task { await load(join(path, name), direction: .deeper) }
                            }
                            if name != dirs.last { divider }
                        }
                        if dirs.isEmpty {
                            Text("No subfolders here").font(Typography.app(13)).foregroundStyle(Palette.textFaint)
                                .frame(maxWidth: .infinity).padding(.vertical, 24)
                        }
                    }
                }
                .id(pathVersion)
                .transition(listTransition)
            }
        }
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: loading)
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: pathVersion)
    }

    private func folderRow(icon: String, label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Palette.textDim).frame(width: 22)
                Text(label).font(Typography.machine(15)).foregroundStyle(Palette.text).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.textFaint)
            }
            .padding(.horizontal, 16).padding(.vertical, 13).contentShape(Rectangle())
        }
        .buttonStyle(.listRow)
    }

    private var divider: some View {
        Rectangle().fill(Palette.hairlineQuiet).frame(height: 1).padding(.leading, 16)
    }

    private func load(_ target: String?, direction: NavDirection) async {
        navDirection = direction
        loading = true
        error = nil
        do {
            let listing = try await client.listDir(path: target)
            withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) {
                path = listing.path
                dirs = listing.entries.filter(\.isDir).map(\.name)
                pathVersion += 1
                loading = false
            }
        } catch let apiError as APIError {
            // `self.error` — a bare `catch` binds an implicit `error`, so unqualified would shadow.
            withAnimation(AppMotion.fade(reduceMotion: reduceMotion)) {
                self.error = "Couldn't open that folder (\(apiError.code))."
                loading = false
            }
        } catch {
            withAnimation(AppMotion.fade(reduceMotion: reduceMotion)) {
                self.error = "Folder browsing needs the herdr fork updated on this machine."
                loading = false
            }
        }
    }

    /// The parent path, staying absolute (root's parent is root).
    private func parent(of p: String) -> String {
        let trimmed = (p != "/" && p.hasSuffix("/")) ? String(p.dropLast()) : p
        let up = (trimmed as NSString).deletingLastPathComponent
        return up.isEmpty ? "/" : up
    }

    private func join(_ base: String, _ name: String) -> String {
        base == "/" ? "/" + name : base + "/" + name
    }
}

/// Non-observable storage for a roster fetched while the list is scrolling.
/// Mutating this reference deliberately does NOT invalidate SwiftUI. Only promoting
/// its value into `displayedRoster` when scrolling becomes idle redraws the list.
private final class AgentRosterPendingBuffer {
    var snapshot: AgentRosterSnapshot?
}

/// Non-observable generation storage for overlapping async roster loads. Advancing
/// this gate every poll must not itself invalidate the SwiftUI tree.
private final class AgentRosterLoadGateBuffer {
    private var gate = AgentRosterLoadGate()

    func begin() -> UInt64 { gate.begin() }
    func accepts(_ token: UInt64) -> Bool { gate.accepts(token) }
}

/// Non-observable gesture state. Scroll activity changes on the first frame of a
/// drag, so storing it in `@State` would rebuild every eager Mac row at exactly the
/// wrong time. The recovery task also lives here so arming it is render-free.
private final class AgentRosterScrollBuffer {
    var isScrolling = false
    /// `agentRosterIsVisible`, for the long-lived tasks that publish rosters: the view copy
    /// they hold keeps the size class and scene phase of the moment it was made.
    var isVisible = false
    var recoveryTask: Task<Void, Never>?

    deinit { recoveryTask?.cancel() }
}

/// Non-observable bookkeeping for the home list's live status stream. Events arrive
/// several times a second across a fleet; none of this may invalidate SwiftUI by
/// itself. Only a patched roster, published through `receiveRoster`, redraws.
private final class AgentRosterLiveEventsBuffer {
    /// Updates received while loads were in flight, replayed onto their snapshots.
    var ledger = AgentLiveUpdateLedger()
    /// An acknowledged stream is open; the 5 s poll relaxes to the backstop.
    var streaming = false
    /// The daemon refused the all-panes request despite advertising `events_v2`.
    /// Sticky for this connection so a later `agent.list` cannot re-enable it.
    var refused = false
    /// When the poll re-fetches while `streaming`: only loads that published count.
    var backstop = AgentListBackstop()
    /// Reloads asked for by events naming an agent pane the list does not show.
    var unlistedReloads = UnlistedPaneReloads()
    /// One coalesced event-driven reload at a time; `reloadAgain` queues exactly one more.
    var reloadTask: Task<Void, Never>?
    var reloadAgain = false
    /// A load of this home has started. Only the first may take the connect pre-warm's list.
    var loadStarted = false

    deinit { reloadTask?.cancel() }
}

/// Live roster changes held for the coalescing window (`AgentRosterCoalescer`), and the
/// one timer that publishes them. Never observed: holding or replacing a roster must not
/// invalidate the list, which is the work being saved.
private final class AgentRosterPublishBuffer {
    var coalescer = AgentRosterCoalescer()
    var flushTask: Task<Void, Never>?

    deinit { flushTask?.cancel() }
}

/// Cross-version scroll-phase observation. The probe sits inside the SwiftUI
/// ScrollView content, finds its UIKit ancestor, and samples UIKit's authoritative
/// tracking/deceleration flags on the display link. This is the same path on iOS 17,
/// iOS 18+, and macOS Designed-for-iPad, so the oldest supported runtime is not left
/// on an unprotected fallback path.
struct ScrollActivityObserver: UIViewRepresentable {
    let isEnabled: Bool
    let onChange: (Bool) -> Void
    var onSample: ((UIScrollView) -> Void)? = nil
    /// Called when a wheel or trackpad scrolls the scroll view, which sets none of the
    /// tracking/dragging/deceleration flags `onSample` sees (see `Coordinator.scrollInput`).
    var onScrollInput: (() -> Void)? = nil
    /// Called when that wheel or trackpad gesture ends or is cancelled.
    var onScrollInputEnded: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(isEnabled: isEnabled, onChange: onChange)
    }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        context.coordinator.onChange = onChange
        context.coordinator.onSample = onSample
        context.coordinator.onScrollInput = onScrollInput
        context.coordinator.onScrollInputEnded = onScrollInputEnded
        context.coordinator.setEnabled(isEnabled)
        context.coordinator.attach(from: uiView)
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onChange: (Bool) -> Void
        var onSample: ((UIScrollView) -> Void)?
        var onScrollInput: (() -> Void)? {
            didSet { scrollInput?.isEnabled = onScrollInput != nil }
        }
        var onScrollInputEnded: (() -> Void)?
        /// Sees wheel and trackpad scrolling, and nothing else. A Mac wheel or trackpad moves the
        /// offset without `isTracking`/`isDragging`/`isDecelerating` (LiveTerminalView's history
        /// paging found the same), so no flag sampled on the display link tells the reader is
        /// scrolling. A pan recognizer receives those scroll events only when it opts in
        /// (`allowedScrollTypesMask`, as LiveTerminalView's agent-scroll pan does on the Mac),
        /// and with `maximumNumberOfTouches` 0 it takes no touch at all, so a finger stays the
        /// scroll view's alone. It recognizes alongside every other recognizer and cancels
        /// nothing, so the scroll view scrolls exactly as before.
        private(set) var scrollInput: UIPanGestureRecognizer?
        private weak var scrollView: UIScrollView?
        private var displayLink: CADisplayLink?
        private var isEnabled: Bool
        private var isActive = false
        private var lastHeartbeatTimestamp: CFTimeInterval = 0
        private var attachmentAttempts = 0

        init(isEnabled: Bool, onChange: @escaping (Bool) -> Void) {
            self.isEnabled = isEnabled
            self.onChange = onChange
        }

        func setEnabled(_ enabled: Bool) {
            guard enabled != isEnabled else { return }
            isEnabled = enabled
            displayLink?.isPaused = !enabled
            if !enabled, isActive {
                isActive = false
                onChange(false)
            }
        }

        func attach(from probe: UIView) {
            guard scrollView == nil else { return }
            var ancestor = probe.superview
            while let view = ancestor {
                if let scrollView = view as? UIScrollView {
                    self.scrollView = scrollView
                    let pan = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
                    pan.allowedScrollTypesMask = .all
                    pan.maximumNumberOfTouches = 0
                    pan.cancelsTouchesInView = false
                    pan.delaysTouchesBegan = false
                    pan.delaysTouchesEnded = false
                    pan.delegate = self
                    pan.isEnabled = onScrollInput != nil
                    scrollView.addGestureRecognizer(pan)
                    scrollInput = pan
                    let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
                    link.isPaused = !isEnabled
                    link.add(to: .main, forMode: .common)
                    displayLink = link
                    return
                }
                ancestor = view.superview
            }
            guard probe.window != nil, attachmentAttempts < 4 else { return }
            attachmentAttempts += 1
            DispatchQueue.main.async { [weak self, weak probe] in
                guard let self, let probe else { return }
                self.attach(from: probe)
            }
        }

        @objc func scrolled(_ pan: UIPanGestureRecognizer) {
            switch pan.state {
            case .began, .changed:
                onScrollInput?()
            case .ended, .cancelled:
                onScrollInputEnded?()
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard isEnabled, let scrollView else { return }
            onSample?(scrollView)
            let active = scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
            if active {
                if !isActive {
                    isActive = true
                    lastHeartbeatTimestamp = link.timestamp
                    onChange(true)
                } else if link.timestamp - lastHeartbeatTimestamp >= 1 {
                    // Rearm the fail-safe without touching SwiftUI state. This also
                    // lets a deliberate long drag exceed the watchdog duration.
                    lastHeartbeatTimestamp = link.timestamp
                    onChange(true)
                }
            } else if isActive {
                isActive = false
                onChange(false)
            }
        }

        /// Called from `dismantleUIView`, i.e. while SwiftUI is tearing the view graph down.
        /// Writing SwiftUI state there is an exclusivity violation that aborts the app
        /// (`swift_beginAccess` fatal in `GraphHost.isUpdating`, TestFlight crash on 1.2.1
        /// (238): leaving Chat while it was still decelerating). So the final "scrolling
        /// ended" is delivered on the next main-queue turn, after the teardown finished.
        func stop() {
            displayLink?.invalidate()
            displayLink = nil
            if let scrollInput {
                scrollInput.view?.removeGestureRecognizer(scrollInput)
                self.scrollInput = nil
            }
            scrollView = nil
            if isActive {
                isActive = false
                let onChange = onChange
                DispatchQueue.main.async { onChange(false) }
            }
        }
    }

    @MainActor
    final class ProbeView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            coordinator?.attach(from: self)
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            coordinator?.attach(from: self)
        }
    }
}

/// Lists the agents on the host; tapping one opens its pane. A failed load is
/// recoverable (retry, or disconnect back to the connect form).
struct TerminalHomeView: View {
    @Environment(\.scenePhase) private var scenePhase
    let client: HerdrClient
    var onDisconnect: () -> Void
    var host: String = ""   // shown in the Settings sheet's connection row
    /// Canonical `host:port` key that scopes saved terminals to THIS connection (a terminal is a pane
    /// on one daemon). Empty only in the DEBUG mock, which has no real terminals.
    var hostKey: String = ""
    /// The herdr session this home shows (#347); nil is the default session.
    var session: String? = nil
    /// Where this home's voice commands act (`VoiceCommandCenter`).
    private var voiceScope: VoiceCommandScope { VoiceCommandScope(host: hostKey, session: session) }
    private var toolsMachineScope: String { "\(hostKey)#\(session ?? "")" }
    /// Switch the app to another herdr session on this machine (nil = default).
    var onSwitchSession: (String?) -> Void = { _ in }
    /// What the app last saw of each session on this machine (#386): this screen starts
    /// from it after a session switch, and keeps it current.
    var sessionCache: SessionSwitchCache? = nil
    var onReconnect: () -> Void = {}
    var onTrustHostKey: (String) -> Bool
    /// The set of panes herdr still lists; anything absent is `stopped`. `nil`
    /// means no census is available yet (the live default) — every agent is
    /// treated as live, the only safe reading. The DEBUG mock passes one so the
    /// stopped section has something to show.
    var livePaneIDs: Set<String>? = nil
    /// True when backed by the self-contained offline `DemoTransport`: shows the
    /// demo banner with one-tap exit and skips persistence, Live Activities, fork
    /// probes, push deep-links, and first-run tutorials.
    var isDemo: Bool = false

    /// How often the connected agent list is re-fetched to stay live. Five seconds is
    /// the production default, and the cadence whenever no live status stream is open
    /// (an older daemon, or between reconnects). The DEBUG scroll-stress harness
    /// injects a shorter value so one UI test crosses many refresh boundaries without
    /// becoming a minute-long wall-clock test.
    var agentListPollIntervalNanoseconds: UInt64 = 5_000_000_000
    /// While an acknowledged `events_v2` status stream is open, rows update from its
    /// events and the list is re-fetched only this often, as a backstop for anything
    /// the stream cannot express.
    var agentListBackstopIntervalNanoseconds: UInt64 = 30_000_000_000
    /// DEBUG stress receipt: exercise the eager Mac stack on the iOS simulator.
    var forceEagerAgentRosterStack = false
    /// DEBUG stress-receipt hook. Normal callers leave it nil.
    var onAgentListScrollPhaseChange: ((Bool) -> Void)? = nil
    /// DEBUG branch receipt. Normal callers leave it nil.
    var onEagerAgentRosterStackAppear: (() -> Void)? = nil
    /// DEBUG invariant hook. This observes the published `@State` value independently
    /// of the state-machine decision that produced it, so an assignment bypass cannot
    /// make the receipt agree with the code under test.
    var onAgentListDisplayedRosterChange: ((Bool) -> Void)? = nil
    /// Agents, account labels, and the already-sorted list are published as one value.
    /// An unchanged fetch leaves this `@State` untouched. Scroll-time fetches go into
    /// the non-observable buffer above, so even recording a pending result cannot ask
    /// SwiftUI to lay the moving list out again.
    @State private var displayedRoster = AgentRosterSnapshot()
    @State private var pendingRoster = AgentRosterPendingBuffer()
    @State private var rosterLoadGate = AgentRosterLoadGateBuffer()
    @State private var rosterScroll = AgentRosterScrollBuffer()
    /// Whether the waiting rows are scrolled out of sight. Held, not observed: only the
    /// needs-you pill redraws when it flips (#551).
    @State private var needsYouSight = NeedsYouSight()
    /// The agent rows' swipe-left actions (#552): one pan on the list's scroll view. Held,
    /// never observed; each row observes only its own swipe.
    @State private var rowSwipes = RowSwipeController()
    @State private var liveEvents = AgentRosterLiveEventsBuffer()
    /// Live events and background refreshes publish through this at most once per
    /// window; a person's action publishes at once (`submitRoster`).
    @State private var rosterPublish = AgentRosterPublishBuffer()
    /// The daemon advertises `events_v2` (from `agent.list` `origin_capabilities`, or
    /// `ping` on a daemon without that field). Observable because it keys the stream
    /// task; it changes at most once or twice per connection.
    @State private var liveEventsSupported = false
    /// The daemon advertises `agent_background_work` (from `origin_capabilities` or `ping`).
    /// When false, no background-work spinner or count is drawn and the status stream does
    /// not subscribe to `agent.background_work_changed`.
    @State private var backgroundWorkSupported = false
    /// The daemon advertises `pane_hibernation` (from `origin_capabilities` or `ping`).
    /// When true, the status stream subscribes to `pane.hibernated`, `pane.woke`, and
    /// `pane.wake_failed`.
    @State private var hibernationSupported = false
    /// Shared hibernation / wake phases across the roster and open panes.
    @State private var wakeStore = PaneWakeStore()
    /// Shared per-pane live `AgentInfo` across the roster and open panes.
    @State private var paneAgentStore = PaneAgentStore()
    /// One shared time source for every status-age badge, owned outside `TerminalHomeView`'s
    /// `@State` so advancing it on a backstop poll or scroll-end invalidates only the roster
    /// rows that read it — never `TerminalHomeView.body`, `TabView`, `PaneKeepAliveContainer`,
    /// `GramView`, `SettingsView`, or `SectionTopBar`.
    @State private var rosterClock = RosterClock()
    /// Bumped at each touch-down under the `HERDR_REDRAW_ON_TOUCH` mock knob (`DebugTouchRedraw`).
    @State private var touchRedrawTick = 0
    private var agents: [AgentInfo] { displayedRoster.agents }
    private var accounts: [CredentialAccount] { displayedRoster.accounts }
    @State private var error: String?
    @State private var loading = true
    /// A tapped retry is in flight. Its button says so, because the error stays on screen
    /// until the attempt ends, up to a connect timeout later.
    @State private var retrying = false
    /// When the last tapped retry failed, so a failure that repeats the same words still
    /// reads as a new attempt. Set only with the failure that retry's own load published
    /// (`load(retry:)`); cleared when the connection recovers or a poll shows another error.
    @State private var retryFailedAt: Date?
    /// The roster on screen is the one `AppContentCache` kept from the last launch, and no
    /// `agent.list` has answered yet. Shows the "Updating" mark until the first load lands
    /// or fails; `rosterValidated` is what says whether anything has connected.
    @State private var showingCachedRoster = false
    /// An `agent.list` has succeeded on this connection. Until then the rows on screen (last
    /// launch's, or another session's) were never confirmed, so every failure is the connect
    /// failing, not a background refresh, and republishes its error and guidance: a Retry
    /// that fails differently (daemon down, then herdr too old) must say so.
    @State private var rosterValidated = false
    @State private var rejectedFingerprint: String?
    @State private var trustFailed = false
    /// Set when the connect failed because herdr is not installed on the host
    /// (`TransportError.herdrNotInstalled`). Drives the install-guidance branch in
    /// `errorView` instead of surfacing the raw stderr. Reset at the start of each load.
    @State private var herdrMissing = false
    /// When `herdrMissing` was triggered because the host's herdr is present but too
    /// old / not the fork (`TransportError.herdrIncompatible`) rather than absent.
    /// Only swaps the guidance heading/subtitle; the fix (install/update the fork) is
    /// the same, so it reuses the same recovery screen.
    @State private var herdrIncompatibleBuild = false
    /// An installed, compatible binary whose API daemon/socket is not responding
    /// needs start/check guidance, not another install.
    @State private var unavailableDaemonHost: String?
    /// Latches the "Copied ✓" state on the install-command copy button.
    @State private var installCmdCopied = false
    /// Owns the Agents list search query and open state outside `TerminalHomeView`'s `@State`,
    /// so typing in the search box invalidates only the roster filter and its field — never
    /// `TerminalHomeView.body`, `TabView`, `PaneKeepAliveContainer`, `GramView`, `SettingsView`,
    /// or `SectionTopBar`.
    @State private var agentSearch = AgentSearchModel()
    /// Measured height of the floating Agents `SectionTopBar`, used as the scroll content's
    /// top margin and the top offset of `NeedsYouPill`, `CachedContentBadge`, skeleton, and
    /// error views so nothing starts under the glass bar. Initialised to the bar's standard
    /// height (`topBar` + 8 pt bottom padding) to avoid a frame-0 jump.
    @State private var agentsHeaderHeight: CGFloat = DesignTokens.Size.topBar + 8
    /// The agent a pending "Restart agent" confirmation is about (nil = no
    /// dialog). Set from the agent card's context menu; a restart interrupts a
    /// busy agent's turn, so it is confirmed before firing.
    @State private var restartCandidate: AgentRow?
    /// A pending Topics switch confirmation (`agent.topics.set_enabled`): the agent, and on or
    /// off. The switch restarts the agent, so it is confirmed first, like Restart agent.
    @State private var topicsSwitchCandidate: TopicsSwitchRequest?
    /// The Topics switch in progress, or how it ended, at the foot of the agents list.
    @State private var topicsSwitchStatus: TopicsSwitchStatus?
    /// The daemon has the owner's per-agent Topics switch (ping `agent_topics_switch`).
    @State private var topicsSwitchSupported = false
    /// herdr honours `when_idle` (`agent_topics_switch_when_idle`): a working agent can finish first.
    @State private var topicsSwitchWhenIdleSupported = false
    /// A pending "Swap subscription" confirmation: which agent, and the target
    /// account. A swap IS a full restart (kills + --resume) onto a different
    /// credential account, so it interrupts a busy turn exactly like the plain
    /// restart above — and is confirmed before firing for the same reason.
    private struct PendingSwap {
        let row: AgentRow
        let account: CredentialAccount
    }
    @State private var swapCandidate: PendingSwap?
    /// Capability-gated native harness transfer. Unlike a subscription
    /// swap, this stages a translated native session and requires review before
    /// the source runtime is interrupted.
    private struct PendingHarnessTransfer: Identifiable {
        let row: AgentRow
        let source: AgentSessionTransferHarness
        let target: AgentSessionTransferHarness
        var id: String {
            "\(row.info.paneID):\(source.rawValue):\(target.rawValue)"
        }
    }
    @State private var transferCandidate: PendingHarnessTransfer?
    @State private var sessionTransferSupported = false
    /// The daemon supports `agent.forget` (ping `agent_forget`), so archived rows offer Close (#380).
    @State private var forgetSupported = false
    /// The archived row awaiting Close confirmation.
    @State private var forgetCandidate: AgentRow?
    /// A long-press menu action that talks to the daemon, run by `.onChange(of: menuAction)`
    /// on the current client. The menus only set it.
    @State private var menuAction: RosterMenuAction?
    enum RosterMenuAction: Equatable {
        case stop(AgentRow), archive(AgentRow), unarchive(AgentRow), closeTerminal(SessionTerminal)
    }
    @State private var sessionTransferHarnesses: Set<AgentSessionTransferHarness> = []
    @State private var checkedSessionTransferCapability = false
    /// A pending rename (nil = no sheet). An agent sets its daemon `name` (a resolvable mention
    /// target — `herdr agent read <name>`); a terminal sets its pane `label` (shown in
    /// `herdr pane list`). Identifiable so it drives a `.sheet(item:)`.
    private enum RenameTarget: Identifiable {
        case agent(AgentRow)
        case terminal(SessionTerminal)
        var id: String {
            switch self {
            case .agent(let row): return "agent:\(row.info.paneID)"
            case .terminal(let terminal): return "terminal:\(terminal.paneID)"
            }
        }
    }
    @State private var renameTarget: RenameTarget?
    /// The roster's pictures for every avatar under this home, and the agent whose picture
    /// the Avatar… sheet is editing (herdrup#538).
    @State private var avatars = AgentAvatarDirectory()
    @State private var avatarRow: AgentRow?
    /// Agent folders and stars (herdrup#552). Empty on a server without `agent_groups`, and
    /// then the list shows no folder rows, no stars and no folder actions.
    @State private var groups = AgentGroupsStore()
    /// The folder a tap is opening right now, whose rows reveal one after another
    /// (`AgentFolderMotion`); cleared once that animation is done.
    @State private var folderReveal: String?
    /// The herdr update for this machine (herdrup#565); see `attachServerUpdate`.
    @State private var serverUpdate: ServerUpdateModel?
    /// The folder-name prompt (a new folder, or a rename) and its text.
    @State private var folderNaming: FolderNaming?
    @State private var folderNameText = ""
    /// Whether this daemon supports sharing an owner folder dynamically with guests (`guest_folder_share`).
    @State private var guestFolderShareSupported = false
    /// The folder currently being shared via the Guest Invite sheet.
    @State private var shareFolderCandidate: ShareFolderTarget?
    /// The agent whose "Move to folder" choices are showing, from its swipe action.
    @State private var moveCandidate: AgentRow?
    private struct ShareFolderTarget: Identifiable {
        let folder: AgentFolder
        /// Who a guest would see in it now.
        let agents: [AgentInfo]
        let asleep: Int
        var id: String { folder.id }
    }
    private enum FolderNaming: Equatable {
        /// A new folder, holding `member` (an agent name) when it was made from an agent row.
        case new(member: String?)
        case rename(AgentFolder)
    }
    @State private var activeCover: ActiveCover?
    /// The terminal belongs to the persistent Agents tab; Gram and Settings own their
    /// native pages, so a covered terminal cannot receive their touches.
    @State private var selectedTab: HomeTab = .agents
    /// Both size classes share the split/detail tree; only navigation chrome adapts.
    @Environment(\.horizontalSizeClass) private var hSizeClass
    /// Row separators are one device pixel, like the system's and Messages'.
    @Environment(\.displayScale) private var displayScale
    /// Internal so the DEBUG desktop reference resets both persisted sidebar keys.
    static let sidebarMinimizedKey = "ui.sidebarMinimized"
    static let sidebarWidthKey = "ui.sidebarWidth"
    static let sidebarPinnedKey = "ui.sidebarPinned"
    /// Floating panel inset from the window's top, leading and bottom edges (v3 spec: 8 pt).
    private static let sidebarInset: CGFloat = DesignTokens.Space.stackMedium
    /// Whether the floating sidebar is currently visible on screen: over the pane while the
    /// overlay is out, or beside it unless the user minimized it.
    private var sidebarVisible: Bool {
        guard hSizeClass == .regular else { return false }
        return sidebarOverlays ? sidebarOverlayOpen : !sidebarMinimized
    }
    /// Whether the floating sidebar is put away in a regular-width window. Compact width has no
    /// floating sidebar, whatever the stored choice says.
    private var sidebarCollapsed: Bool {
        hSizeClass == .regular && !sidebarVisible
    }
    /// The sidebar stands beside the pane and takes its room: a wide regular window, sidebar out.
    private var sidebarTiled: Bool {
        hSizeClass == .regular && !sidebarOverlays && !sidebarMinimized
    }
    /// The pane header keeps room for the round Show sidebar button: always while the sidebar
    /// floats over the pane (so opening it moves nothing in the pane), and while a tiled sidebar
    /// is minimized. The button itself is there only while the sidebar is away
    /// (`sidebarCollapsed`).
    private var detailShowsSidebarButton: Bool {
        hSizeClass == .regular && (sidebarOverlays || sidebarMinimized)
    }
    /// A portrait window or one narrower than `sidebarOverlayBelow` (an unfolded phone, any
    /// portrait iPad): the sidebar floats over the pane, as Messages' does, instead of narrowing
    /// it (`SidebarSlide.overlays(in:)`). Mirrors the window `adaptiveLayout` reads.
    @State private var sidebarOverlays = false
    /// The user pinned the sidebar: where it would float it stands beside the pane instead, if
    /// both fit (`SidebarSlide.canPin(in:)`). Remembered across launches.
    @AppStorage(Self.sidebarPinnedKey) private var sidebarPinned = false
    /// The sidebar would float in this window unless pinned, and both fit: the pin button shows.
    @State private var sidebarPinOffered = false
    /// Whether the overlay sidebar is out. Not remembered: it comes out when the pane has
    /// nothing to show (no agent open) and goes away when something is chosen in it.
    @State private var sidebarOverlayOpen = false
    /// Shared claim for the overlay sidebar's close drag so a drag starting on a tab button
    /// does not also fire that button when the finger lifts. Not observable: zero redraws.
    @State private var sidebarDragClaim = DragClaim()
    /// Whether the overlay sidebar should be out by default for the current pane state:
    /// only when the pane has nothing to show (`selectedTab == .agents && frontID == nil`).
    private var overlayShowsByDefault: Bool {
        selectedTab == .agents && frontID == nil
    }
    /// Whether the floating sidebar is collapsed, remembered across launches.
    /// Remember deliberate changes across launches, never system adaptation.
    @AppStorage(Self.sidebarMinimizedKey) private var sidebarMinimized = false
    /// The floating sidebar's width, remembered across launches (default 400, range 320...460).
    @AppStorage(Self.sidebarWidthKey) private var sidebarWidth = Double(DesignTokens.Size.sidebarDefault)
    /// Live width while the user is dragging the sidebar's trailing edge; nil at rest. Gesture
    /// state: SwiftUI clears it when the drag ends, is cancelled, or loses its handle (a compact
    /// transition), so an interrupted drag leaves no preview behind. Only a completed drag
    /// writes `sidebarWidth` (herdrup #1127).
    @GestureState private var draggingSidebarWidth: CGFloat?
    /// Pointer hover state on the sidebar's trailing resize strip.
    @State private var sidebarResizerHovered = false
    /// Clamp bounds for the floating sidebar (320...460 pt).
    private static let sidebarWidthRange: ClosedRange<CGFloat> =
        DesignTokens.Size.sidebarMin...DesignTokens.Size.sidebarMax
    /// iPad: which grouped detail the sidebar index has selected (rendered in the split's
    /// detail column). Defaults to Machines so the split opens on a section, not blank.
    @State private var settingsAnchor: SettingsSection? = .machines
    /// One-shot navigation request for compact Settings' NavigationStack (e.g. Listen → Voice).
    @State private var settingsRoute: SettingsRouteRequest?
    /// iPad: the ⌘/ keyboard-shortcut reference sheet.
    @State private var showShortcuts = false
    /// Terminal font size preference (points), shared app-wide via UserDefaults with the
    /// per-pane ⋯ control; driven here by ⌘+ / ⌘- / ⌘0 (Mac + hardware keyboard).
    @AppStorage("terminal.fontSize") private var terminalFontSize: Double = 12.5
    /// The UI text-size setting. Read in `body` purely to observe it, so the home
    /// re-renders at the new `Typography.scale` when it changes — WITHOUT the
    /// identity churn `.id()` would cause (which reset the tab / terminal panes).
    @AppStorage("ui.fontScale") private var uiFontScale: Double = 1.0
    /// The one-time GitHub star bar (`GitHubStarPrompt`): owner prompts sent so far (counted
    /// by the pane's `submitPrompt`) and whether the bar was answered. See `showStarPrompt`.
    @AppStorage(GitHubStarPrompt.sentPromptsKey) private var starPromptSends = 0
    @AppStorage(GitHubStarPrompt.answeredKey) private var starPromptAnswered = false
    /// The bar's measured height (it grows with the text size), for the roster's bottom margin.
    @State private var starPromptHeight: CGFloat = 56
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Unread agent→owner grams, badged on the Gram tab. Session-scoped; written
    /// by GramView while visible and by an ambient poll (below) while it isn't.
    /// Only the badge/sidebar readers observe this object: publishing a count must not
    /// rebuild the tab host while a message's context menu is handling a touch.
    @State private var gramUnread = GramUnreadTracker()
    /// Session-scoped prompt history store; observed only by the clock button and its sheet.
    @State private var promptLog = PromptLogStore()
    @AppStorage(PromptLogPreference.includeGuestsKey) private var promptLogIncludeGuests = false
    /// Gram's Inbox/Saved selection, owned HERE rather than inside `GramView` because on regular
    /// width the selector is rendered in the split view's sidebar — a sibling column of the page
    /// it drives. Shared by both layouts, so the phone's header toggle and the sidebar rows read
    /// and write the same value.
    @State private var gramShowingSaved = false
    /// One-shot signal for the sidebar's refresh button. A sidebar button cannot call `GramView`'s
    /// async `load`, so it bumps this and the page's `onChange` performs the reload.
    @State private var gramRefreshToken = 0
    /// One-shot signal for the sidebar's Read-all button, same reason as `gramRefreshToken`:
    /// a sidebar button cannot call `GramView`'s async mark-read pass directly.
    @State private var gramReadAllToken = 0
    /// One-shot signal for a tap on Gram while it is already selected (the phone's tab bar, the
    /// iPad's section bar and rail): the feed goes to its newest message (`GramView.newestToken`).
    @State private var gramNewestToken = 0
    /// The Gram search on regular width. The field sits at the top of the sidebar (a sibling
    /// column of the page it filters), so the text lives here and reaches `GramView` as a
    /// binding; the phone keeps the page's own search toggle instead.
    @State private var gramSearch = ""
    /// Focus of the sidebar's Gram search, so ⌘F can put the cursor in it.
    @FocusState private var gramSearchFocused: Bool
    /// The pending ⌘F request while a collapsed sidebar slides in: closing the sidebar again
    /// clears it, so a late focus never lands in a hidden field.
    @State private var gramSearchFocusRequest: UUID?
    /// First launch shows the gestures tutorial once; the "Gestures" tab reopens it.
    @AppStorage("hasSeenGesturesHelp") private var hasSeenGesturesHelp = false

    /// DEBUG screenshot/UI-test modes are deterministic fixtures, not first-run
    /// product sessions. Suppress the one-time tutorial for every current and future
    /// mock mode so a clean simulator cannot cover the surface a test is measuring.
    private var shouldShowFirstRunGesturesHelp: Bool {
        if isDemo { return false }
        #if DEBUG
        return ScreenshotMock.mode == nil
        #else
        return true
        #endif
    }
    /// True when the connected daemon is ordinary `herdrdev/herdr` (`probeFork() == .notFork`).
    /// No full-screen notice is shown; fork-only tabs, settings and menu actions stay hidden,
    /// and Settings › Machines offers a single quiet link to the HerdrUp version.
    @State private var isOrdinaryHerdr = false
    @State private var probingFork = false
    @State private var identifiedFork = false
    /// A presentation of this home is up (`coversChat`: its sheets, a roster dialog,
    /// the section bar's prompt history), so the pane under it shows no reply as seen;
    /// ORed into the `chatCoveredAbove` it receives (`RootView`'s) and handed down.
    @State private var panesCovered = false

    /// The bottom tabs. Terminal is deliberately absent — a terminal fronts a
    /// keep-mounted pane over the tabs rather than being one.
    ///
    /// ONE definition of the sections (#360): the iPhone `TabView`, the iPad/Mac sidebar
    /// bar and the minimised rail all read label and icon from here, so they cannot drift.
    private enum HomeTab: Hashable, CaseIterable {
        case agents, gram, settings

        var label: String {
            switch self {
            case .agents: return "Agents"
            case .gram: return "Gram"
            case .settings: return "Settings"
            }
        }

        /// The SF Symbol. A system tab bar draws the `.fill` variant; the sidebar bar does
        /// the same explicitly with `.environment(\.symbolVariants, .fill)`.
        var icon: String {
            switch self {
            case .agents: return "square.grid.2x2"
            case .gram: return "bubble.left.and.bubble.right"
            case .settings: return "gearshape"
            }
        }
    }

    /// The only remaining MODAL covers: the new-agent form and the first-run gestures
    /// tutorial. Gram and Settings became persistent tabs (#88).
    private enum ActiveCover: Int, Identifiable {
        case newAgent, gestures
        var id: Int { rawValue }
    }

    /// Recently-opened terminals, kept MOUNTED (in `PaneKeepAliveContainer`) so reopening is
    /// instant. Most-recently-used LAST; the pane whose id == `frontID` is the one on screen,
    /// `nil` means the agents list is showing. Bounded to `maxLivePanes` (LRU eviction ⇒ that
    /// slot's view unmounts ⇒ its stream/SSH connection closes). See `open(_:)`.
    @State private var slots: [PaneSlot] = []
    @State private var frontID: String?
    /// Pane ids ever OBSERVED live in `agent.list`. A slot is pruned only once it has been seen
    /// live and then vanishes — so a still-BOOTING spawn pane (absent from agent.list by design
    /// while its composer comes up) is never reaped mid-delivery.
    @State private var everLive: Set<String> = []
    /// A tapped push deep-links to its agent (see PushCenter). Observed here (a singleton, so it
    /// survives this view's `.id(session)` remount); consumed once the list has loaded.
    @ObservedObject private var push = PushCenter.shared
    /// A freshly-spawned pane held while the New-agent cover animates away, then opened in the
    /// cover's onDismiss (fronting a keep-mounted pane, not a nav push, so the historically
    /// fragile "push while dismissing a cover" no longer applies — but the deferral is kept as
    /// cheap safety).
    @State private var pendingOpenSlot: PaneSlot?
    /// Plain-shell terminals on the machine's herdr session, read from `pane.list` whenever
    /// the home refreshes its agent list (shared across desktop, web and iOS).
    @State private var sessionTerminals = SessionTerminalsStore()
    private static let maxLivePanes = 3
    // Only the quiet tail (idle) starts collapsed — the model forbids a
    // collapsed group from ever hiding something that wants attention.
    @State private var collapsed: Set<AgentGroup> = Set(AgentGroup.allCases.filter { $0.startsCollapsed })
    /// The reader opened or closed the idle group; from then on only `collapsed` decides.
    @State private var idleToggled = false
    /// The Terminals section starts collapsed like the idle agents — a compact header row
    /// (TERMINALS · N) the reader expands on demand, so it never competes with the herd.
    @State private var terminalsCollapsed = true
    /// The Archived section (issue #173) starts collapsed too — archived agents are
    /// the least-active thing on screen, so they stay tucked behind an ARCHIVED · N row.
    @State private var archivedCollapsed = true
    /// The sidebar section bar's selected pill, shared so it slides between tabs.
    @Namespace private var sidebarTabSelection
    /// Sidebar-row hover → the empty detail column's glyph field. A reference, never
    /// reassigned, so hovering the roster does not invalidate this view.
    @State private var glyphFieldSpotlight = TerminalGlyphFieldView.Spotlight()
    /// The machine's running herdr sessions (#347); the pills show with two or more.
    @State private var runningSessions: [HerdrSession] = []
    /// Needs-you counts in the sessions this home is NOT on, by session name.
    @State private var otherSessionsNeedYou: [String: Int] = [:]

    /// The whole list derived once when the displayed roster changes. The grouping,
    /// fail-closed placement, stable order, count and quiet flag all live in
    /// HerdrKit's tested `AgentList`, not in SwiftUI's render path.
    private var fullList: AgentList { displayedRoster.agentList }

    /// What each agent types into the empty detail column's glyph field.
    private var glyphFieldLines: [TerminalGlyphFieldView.Line] {
        fullList.sections.flatMap { $0.rows }.map(glyphFieldLine)
    }

    private func glyphFieldLine(_ row: AgentRow) -> TerminalGlyphFieldView.Line {
        let tone: TerminalGlyphFieldView.Tone
        switch row.group {
        case .needsYou, .unrecognised: tone = .waiting
        case .stopped: tone = .died
        case .working: tone = .working
        case .idle: tone = row.status == .done ? .done : .dim
        }
        return .init(id: row.id, text: "\(row.title) › \(AgentRosterCard.subtitle(row.info))", tone: tone)
    }

    /// The ordered LIVE agents a pushed pane can page through with a horizontal swipe.
    /// DELIBERATELY the full sorted live list (`AgentList.rows`, needs-you first), NOT the
    /// search-filtered/collapsed `visibleSections` — paging navigates the whole herd, not
    /// the current search view; a stopped pane is excluded since it has no stream to open.
    /// Snapshotted into the pushed pane at open time.
    private var orderedSiblings: [AgentInfo] { fullList.rows.filter(\.isLive).map(\.info) }

    /// Front a terminal, keeping it (and up to `maxLivePanes-1` others) MOUNTED. Re-opening a
    /// still-mounted pane just LRU-bumps it — instant, its stream never closed. A new pane is
    /// appended (MRU) and the least-recently-used non-front slot is evicted past the cap
    /// (removal unmounts it → `Coordinator.stop()` closes its stream + SSH connection).
    private func open(_ slot: PaneSlot) {
        if let i = slots.firstIndex(where: { $0.paneID == slot.paneID }) {
            // Already mounted → keep it warm (instant), but REFRESH its metadata: a re-open from
            // the list carries a fresh title/agent/roster. Identity is the pane id (`.id`), so
            // replacing the struct does NOT remount the pane or reset its @State. Guard so a spawn
            // re-open (`siblings:[]`, which must not page mid-delivery) can't clobber a good
            // roster, and keep the ORIGINAL one-shot prefill.
            let existing = slots.remove(at: i)
            slots.append(PaneSlot(paneID: existing.paneID, title: slot.title,
                                  agent: slot.agent ?? existing.agent,
                                  initialReply: existing.initialReply,
                                  siblings: slot.siblings.isEmpty ? existing.siblings : slot.siblings))
        } else {
            slots.append(slot)
            while slots.count > Self.maxLivePanes {
                slots.removeFirst()         // LRU is index 0 and never the just-appended new front
            }
        }
        // A fronted pane must overlay the AGENTS tab: that is where the tab-bar hide is
        // declared, so a pane opened from a push deep-link while Gram/Settings is showing
        // would otherwise leave the tab bar drawing over it. Selecting Agents keeps every
        // open path (row tap, deep-link, spawn, swipe-paging) consistent.
        selectedTab = .agents
        frontID = slot.paneID
        setSidebarOverlay(false)
    }

    /// A roster menu's daemon action. A failure is disclosed, not swallowed; `\(e)` surfaces
    /// the APIError's "code: message" (`.localizedDescription` bridges to a generic string).
    private func run(_ action: RosterMenuAction) async {
        switch action {
        case .closeTerminal(let terminal):
            await deleteTerminal(terminal)
            return
        case .stop(let row):
            await perform(verb: "stop", title: row.title) {
                try await client.closePane(paneID: row.info.paneID)
            }
        case .archive(let row):
            await perform(verb: "archive", title: row.title) {
                // Attributed on purpose. Without `by`/`reason` the daemon records
                // `by: "api"` and no reason — the same shape it writes for a pane that
                // merely died, so a deliberate archive would be indistinguishable from
                // bookkeeping to anything reading the record later.
                try await client.archiveAgent(target: row.info.paneID,
                                              reason: HerdrKit.appArchiveReason,
                                              by: HerdrKit.appArchiveActor)
            }
        case .unarchive(let row):
            // Resume the preserved session into a fresh pane, restoring the agent's
            // identity. Target by name (or terminal id): the pane id no longer resolves.
            let target = unarchiveTarget(row.info)
            await perform(verb: "unarchive", title: row.title) {
                try await client.unarchiveAgent(target: target)
            }
        }
    }

    /// Turns an agent's topics on or off (`agent.topics.set_enabled`), which restarts it: the
    /// banner at the list's foot shows it working, then how it ended; the list reloads.
    /// `whenIdle`: a working agent finishes its turn first; herdr holds the switch (`scheduled`)
    /// and lists it as `topics_switch_pending` until the agent goes idle.
    private func switchTopics(_ request: TopicsSwitchRequest, whenIdle: Bool) async {
        topicsSwitchStatus = .working(request)
        do {
            let result = try await client.agentTopicsSetEnabled(target: request.paneID, enabled: request.enabled,
                                                                whenIdle: whenIdle)
            topicsSwitchStatus = TopicsSwitchStatus(request, result)
        } catch {
            topicsSwitchStatus = .failed(request, TopicsSwitchStatus.describe(error))
        }
        await load()
    }

    /// Cancel pending switch: HerdrKit reads the agent fresh and sends the cancel only while
    /// herdr still holds the switch, since the listed row can be stale (herdrup#802). If herdr
    /// already applied it, nothing is sent and the banner says so; the list reloads either way.
    private func cancelPendingTopicsSwitch(_ request: TopicsSwitchRequest) async {
        topicsSwitchStatus = .working(request)
        do {
            switch try await client.agentTopicsCancelPendingSwitch(target: request.paneID) {
            case .answered(let result):
                topicsSwitchStatus = TopicsSwitchStatus(request, result)
            case .notPending(let topicsEnabled):
                topicsSwitchStatus = .noLongerPending(request, topicsEnabled: topicsEnabled)
            }
        } catch {
            topicsSwitchStatus = .failed(request, TopicsSwitchStatus.describe(error))
        }
        await load()
    }

    /// One daemon action on a roster row: run `op`, then reload the roster. A failure is
    /// disclosed as "couldn't <verb> <title>: <error>" and skips the reload.
    private func perform(verb: String, title: String, _ op: () async throws -> Void) async {
        do {
            try await op()
        } catch let e {
            error = "couldn't \(verb) \(title): \(e)"
            return
        }
        await load()
    }

    /// Close a terminal: end its shell pane server-side (`pane.close`), unmount any live slot,
    /// and refresh `pane.list` so it drops out of the list.
    private func deleteTerminal(_ terminal: SessionTerminal) async {
        do {
            try await sessionTerminals.closeTerminal(paneID: terminal.paneID, client: client)
        } catch let api as APIError where api.code == "pane_not_found" {
            await sessionTerminals.refresh(client: client)
        } catch let e {
            error = "couldn't close terminal: \(e)"
            await sessionTerminals.refresh(client: client)
        }
        if frontID == terminal.paneID { frontID = nil }
        slots.removeAll { $0.paneID == terminal.paneID }
    }

    /// Front the pane a tapped push targeted (PushCenter.pendingPaneID), once the agent list has
    /// loaded so the swipe roster + identity resolve. Opens best-effort even if the agent has since
    /// gone (the pane then shows its exited state). Consumes the target so it fires once.
    private func applyDeepLink(afterLoad: Bool = false) {
        guard !isDemo else { return }
        guard let paneID = push.pendingPaneID else { return }
        // The load that just finished may be held in the coalescing window; the push
        // opens against it.
        if afterLoad { flushRoster() }
        // A refresh completed during momentum scrolling may be buffered rather than
        // displayed. An explicit push should still resolve against that newest data;
        // reading it here does not publish or relayout the roster under the gesture.
        let sourceRoster = afterLoad ? (pendingRoster.snapshot ?? displayedRoster) : displayedRoster
        let info = sourceRoster.agents.first { $0.paneID == paneID }
        // On the onChange path (not post-load), only open once the target RESOLVES against the roster.
        // If it doesn't — an empty roster (first load) OR a stale one (agent spawned from the desktop
        // since the last refresh) — opening now would give a bare paneID title AND a sibling list that
        // doesn't contain it, so swipe-paging would be dead for that slot's whole life. Instead kick a
        // refresh (if one isn't already running) and let the post-load `afterLoad: true` call open it
        // with the fresh identity + roster. The afterLoad call always proceeds — even an unresolved
        // target opens best-effort then (the agent is genuinely gone → its pane shows the exited state).
        if !afterLoad, info == nil {
            if !loading { Task { await load() } }
            return
        }
        push.pendingPaneID = nil
        let siblings = sourceRoster.agentList.rows.filter(\.isLive).map(\.info)
        open(PaneSlot(paneID: paneID, title: info?.displayName ?? paneID, agent: info,
                      initialReply: "", siblings: siblings))
    }

    private var visibleTabs: [HomeTab] {
        isOrdinaryHerdr ? [.agents, .settings] : HomeTab.allCases
    }

    /// A tapped gram push selects the Gram tab. Like `applyDeepLink`, it is consumed on
    /// the onChange path (app already up) AND post-load (a cold-launch tap set the flag
    /// before this view existed). Leaving it armed lets a later trigger re-invoke it.
    private func openGramIfPending() {
        guard !isDemo, push.pendingGram, !isOrdinaryHerdr else { return }
        // A modal sheet is up, OR a spawned pane is queued to open: DEFER, do not
        // consume. Consuming here would dismiss the sheet out from under the user (e.g.
        // mid new-agent entry) and swallow the tap. Leave the push armed; the sheet's
        // onDismiss re-invokes this once it's gone (and a queued spawn wins there,
        // deliberately leaving the push pending rather than yanking the new terminal).
        if activeCover != nil || pendingOpenSlot != nil { return }
        push.pendingGram = false
        // Drop any fronted terminal so the Gram tab is visible (the pane stays MOUNTED,
        // so reopening it later is instant), and dismiss any overlay sidebar even if Gram
        // was already selected.
        frontID = nil
        selectedTab = .gram
        setSidebarOverlay(false)
    }

    /// Swipe-page from the fronted pane to its prev/next sibling (clamped). `open()`s the
    /// neighbour — instant if it is already mounted.
    private func navigate(from slot: PaneSlot, delta: Int) {
        guard let i = slot.siblings.firstIndex(where: { $0.paneID == frontID }),
              slot.siblings.indices.contains(i + delta) else { return }
        let next = slot.siblings[i + delta]
        open(PaneSlot(paneID: next.paneID, title: next.displayName, agent: next,
                      initialReply: "", siblings: slot.siblings))
    }

    /// The on-screen item directly above the open sidebar row: its bottom separator would
    /// touch the open row's highlight, so it is hidden (Messages does the same). A row is
    /// identified by its pane ID, a group's disclosure row ("Idle  4 ›") by `disclosureKey`,
    /// a folder row by `folderKey`.
    private func itemAboveOpenRow(_ sections: [AgentFolderLayout.Section]) -> String? {
        guard hSizeClass == .regular, let frontID else { return nil }
        var previous: String?
        for section in sections {
            let isCollapsed = isFolded(section.group)
            if section.group.startsCollapsed {
                previous = Self.disclosureKey(section.group)
            }
            guard !isCollapsed else { continue }
            for item in section.items {
                switch item {
                case .agent(let row, _, _):
                    if row.info.paneID == frontID { return previous }
                    previous = row.info.paneID
                case .folder(let summary):
                    previous = Self.folderKey(summary.folder.id)
                }
            }
        }
        return nil
    }

    /// The search result row directly above the open sidebar row, so its bottom separator
    /// does not touch the open row's highlight.
    private func itemAboveOpenSearchRow(_ results: [AgentRosterSearch.Entry]) -> String? {
        guard hSizeClass == .regular, let frontID,
              let index = results.firstIndex(where: { $0.row.info.paneID == frontID }),
              index > 0 else { return nil }
        return results[index - 1].row.info.paneID
    }

    private static func disclosureKey(_ group: AgentGroup) -> String { "disclosure:\(group)" }

    /// The iPad (regular-width) layout: an iMessage-style floating sidebar panel on
    /// `groundMachine`. In a wide window it stands beside the detail column, with drag-to-resize
    /// on its trailing edge and smooth collapse/expand; in a portrait window or one narrower
    /// than `sidebarOverlayBelow` it floats over the full-width pane, dimming it
    /// (`SidebarSlide.overlays(in:)`). Compact width (iPhone) keeps
    /// `detailColumn` full-screen with its system tab bar and terminal overlay unchanged.
    private var adaptiveLayout: AnyView {
        AnyView(GeometryReader { geometry in
            let window = CGSize(
                width: geometry.size.width + geometry.safeAreaInsets.leading + geometry.safeAreaInsets.trailing,
                height: geometry.size.height + geometry.safeAreaInsets.top + geometry.safeAreaInsets.bottom)
            agentActions(
                ZStack(alignment: .topLeading) {
                    Palette.groundMachine.ignoresSafeArea()

                    detailColumn
                        .environment(\.detailLeadingSidebarClearance, detailLeadingSidebarClearance(in: geometry))
                        .overlay(alignment: .topLeading) {
                            // Created only while collapsed: kept at zero opacity it stayed in the
                            // accessibility tree over the pane header's Back button, so a tap meant
                            // for it closed the pane.
                            // The same goes for the overlay sidebar: hidden from accessibility
                            // under the dim, the button still counted as a second toggle. Its
                            // room in the header stays (`detailShowsSidebarButton`).
                            if sidebarCollapsed {
                                showSidebarButton(in: geometry)
                                    .transition(reduceMotion || !AppMotion.allowed
                                        ? .opacity
                                        : .opacity.combined(with: .scale(scale: 0.7)).combined(with: .offset(x: -14)))
                            }
                        }
                        .padding(.leading, detailLeadingPadding(in: geometry))
                        // The conversation's leading resize band starts past the sidebar strip's
                        // half over this pane, so each handle keeps its own band (herdrup #1128).
                        .environment(\.sidebarResizeEdge, sidebarResizeEdge(in: geometry))
                        .animation(
                            draggingSidebarWidth == nil ? AppMotion.sidebar(reduceMotion: reduceMotion) : nil,
                            value: sidebarMinimized
                        )

                    if hSizeClass == .regular {
                        floatingSidebar(in: geometry)
                        if !sidebarOverlays {
                            sidebarResizeHandle(in: geometry)
                        }
                    }
                }
                .tint(Palette.brand)
                // Floating over the pane in a portrait or narrow window (iPadOS' rule). Entering
                // that mode, the sidebar comes out only when the pane has nothing to show.
                .onChange(of: SidebarSlide.overlays(in: window), initial: true) {
                    updateSidebarPlacement(in: window)
                }
                .onChange(of: SidebarSlide.canPin(in: window)) { updateSidebarPlacement(in: window) }
                .onChange(of: sidebarPinned) {
                    withAnimation(AppMotion.sidebar(reduceMotion: reduceMotion)) {
                        updateSidebarPlacement(in: window)
                        // Unpinned from inside the sidebar: it stays out until put away.
                        if sidebarOverlays { sidebarOverlayOpen = true }
                    }
                }
                // Closing the agent open in the pane brings the overlay sidebar back to pick the
                // next one (Gram's own push leaves Agents, so it stays away).
                .onChange(of: frontID) { _, id in
                    if id == nil && selectedTab == .agents && sidebarOverlays { setSidebarOverlay(true) }
                }
                // Hardware-keyboard shortcuts (iPad): ⌘K hides/shows the sidebar, ⌘/ opens the
                // shortcut reference. Hidden zero-size buttons carry the key bindings.
                .background { keyboardShortcuts }
                // A collapsed sidebar stays mounted (offscreen, not hit-testable): its search
                // fields give up the keyboard, and a pending ⌘F focus is dropped. Only when a
                // floating sidebar actually collapses: in compact width ⌘K still flips the stored
                // choice, but the search fields on screen there share these bindings.
                .onChange(of: sidebarCollapsed) { _, collapsed in
                    guard collapsed else { return }
                    gramSearchFocusRequest = nil
                    agentSearch.requestBlur()
                    gramSearchFocused = false
                }
                .sheet(isPresented: $showShortcuts) {
                    ShortcutsSheet(onClose: { showShortcuts = false })
                        .presentationDetents([.medium])
                        .presentationDragIndicator(.visible)
                }
                .coversChat(showShortcuts)
            )
            // Pass the window controls' corner on for `SectionTopBar` inside the floating panel.
            .environment(\.sectionWindowControls, sectionWindowControls(geometry))
        })
    }

    /// Clamps a sidebar width to the allowed `320...460` range.
    private func clampedSidebarWidth(_ width: CGFloat) -> CGFloat {
        min(Self.sidebarWidthRange.upperBound, max(Self.sidebarWidthRange.lowerBound, width.rounded()))
    }

    /// Maximum sidebar width that still leaves at least `sidebarMin` (320 pt) for the detail
    /// column in narrow iPad windows or tall foldable layouts.
    private func maxSidebarWidth(in geometry: GeometryProxy) -> CGFloat {
        let totalWidth = geometry.size.width + geometry.safeAreaInsets.leading + geometry.safeAreaInsets.trailing
        guard totalWidth > 0 else { return Self.sidebarWidthRange.upperBound }
        let room = totalWidth - DesignTokens.Size.sidebarMin - Self.sidebarInset
        return min(Self.sidebarWidthRange.upperBound, max(Self.sidebarWidthRange.lowerBound, room))
    }

    /// The rendered floating sidebar width: active drag width if dragging, else persisted width,
    /// clamped to both `320...460` and the window's available room.
    private func effectiveSidebarWidth(in geometry: GeometryProxy) -> CGFloat {
        let raw = draggingSidebarWidth ?? CGFloat(sidebarWidth)
        let clamped = clampedSidebarWidth(raw)
        return min(clamped, maxSidebarWidth(in: geometry))
    }

    /// The width a drag of `translation` proposes: from the committed width, never a preview,
    /// clamped to `320...460` and the window's room.
    private func draggedSidebarWidth(_ translation: CGFloat, in geometry: GeometryProxy) -> CGFloat {
        let start = min(clampedSidebarWidth(CGFloat(sidebarWidth)), maxSidebarWidth(in: geometry))
        return min(clampedSidebarWidth(start + translation), maxSidebarWidth(in: geometry))
    }

    /// The sidebar resize strip's touch width: 6 pt with a pointer (the Mac), 22 pt on touch.
    private static var sidebarHandleHitWidth: CGFloat {
        ProcessInfo.processInfo.isiOSAppOnMac ? DesignTokens.Space.stackSmall : 22
    }

    /// Where, in window coordinates, the sidebar's resize strip stops taking touches: it
    /// straddles the panel's edge, so its outer half lies over the pane beside it. 0 when no
    /// strip is drawn or hit-tests.
    /// Over the pane, the closed sidebar's leading pull strip (`SidebarSlide.edgeWidth`) takes
    /// that band instead.
    private func sidebarResizeEdge(in geometry: GeometryProxy) -> CGFloat {
        if hSizeClass == .regular && sidebarOverlays {
            return sidebarOverlayOpen ? 0 : geometry.safeAreaInsets.leading + SidebarSlide.edgeWidth
        }
        guard sidebarTiled else { return 0 }
        return Self.sidebarInset + effectiveSidebarWidth(in: geometry) + Self.sidebarHandleHitWidth / 2
    }

    /// Leading padding applied to `detailColumn` on regular width so it sits beside the floating
    /// panel (`inset + panelWidth`) when expanded and fills the window (`0`) when collapsed or
    /// when the panel floats over it.
    private func detailLeadingPadding(in geometry: GeometryProxy) -> CGFloat {
        guard sidebarTiled else { return 0 }
        return max(0, Self.sidebarInset + effectiveSidebarWidth(in: geometry) - geometry.safeAreaInsets.leading)
    }

    /// Width of the iPad's top-leading inline window controls (●●●), or 0 in full screen / Mac.
    private func windowCornerLeading(in geometry: GeometryProxy) -> CGFloat {
        guard appWindowsHaveChrome, !ProcessInfo.processInfo.isiOSAppOnMac else { return 0 }
        if #available(iOS 26.0, *) {
            return geometry.containerCornerInsets.topLeading.width
        }
        return 0
    }

    /// Leading clearance `PaneHeaderBackButton` adds while the round glass "Show sidebar" button
    /// sits at the detail header's leading edge (`detailShowsSidebarButton`).
    private func detailLeadingSidebarClearance(in geometry: GeometryProxy) -> CGFloat {
        guard detailShowsSidebarButton else { return 0 }
        let cornerLeading = windowCornerLeading(in: geometry)
        let extraForWindowControls = cornerLeading > 0 ? max(0, cornerLeading - DesignTokens.Space.stackMedium) : 0
        return DesignTokens.Size.topBarRow + DesignTokens.Space.stackLarge + extraForWindowControls
    }

    /// The floating sidebar panel: inset 8 pt from top, leading and bottom edges, 18 pt
    /// continuous corners, `ground` fill, 1 pt `hairline` inner border, no shadow.
    ///
    /// Type-erased to `AnyView` (along with `floatingSidebarTabContent`, `detailColumn`,
    /// `agentsBody`, `agentRosterScrollContent`, `agentRosterStack`, and each roster section)
    /// so iPad's `adaptiveLayout` does not nest `detailColumn` and the entire sidebar/roster
    /// tree into a single monolithic opaque `some View` type whose stack frame and
    /// `libswiftCore` type-metadata demangling blow past real iPad's 1 MB main-thread stack
    /// (observed on iPad16,8 / iPadOS 26.6.1 in v1.3.37 build 282).
    private func floatingSidebar(in geometry: GeometryProxy) -> AnyView {
        let inset = Self.sidebarInset
        let panelWidth = effectiveSidebarWidth(in: geometry)
        let panelShape = RoundedRectangle(cornerRadius: DesignTokens.Radius.group, style: .continuous)
        let topSafe = max(0, geometry.safeAreaInsets.top - inset)
        let leadingSafe = max(0, geometry.safeAreaInsets.leading - inset)
        let overlays = sidebarOverlays

        return AnyView(
            ZStack {
                Palette.ground
                VStack(spacing: 0) {
                    floatingSidebarTabContent
                }
                .animation(AppMotion.fade(reduceMotion: reduceMotion), value: loading && agents.isEmpty)
                // #360: the sections live in the iPhone tab bar's shape at the bottom of the
                // panel, with the Topics switch notice above them. A safe-area inset (not an
                // overlay) so the lists end above both and can still scroll their last row
                // into view.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        topicsSwitchNotice
                        sidebarTabBar
                    }
                }
                .safeAreaPadding(.top, topSafe)
                .safeAreaPadding(.leading, leadingSafe)
            }
            .environment(\.sectionBarCompactActionSlots, true)
            .frame(width: panelWidth)
            .frame(maxHeight: .infinity)
            .clipShape(panelShape)
            .overlay {
                panelShape
                    .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
                    .allowsHitTesting(false)
            }
            .padding(EdgeInsets(top: inset, leading: inset, bottom: inset, trailing: 0))
            .ignoresSafeArea(.container, edges: [.top, .bottom, .leading])
            .modifier(SidebarSlide(
                shown: sidebarVisible,
                overlays: overlays,
                travel: panelWidth + inset + 24,
                leadingSafeArea: geometry.safeAreaInsets.leading,
                reduceMotion: reduceMotion,
                animation: overlays
                    ? AppMotion.sidebarOverlay(reduceMotion: reduceMotion)
                    : (draggingSidebarWidth == nil ? AppMotion.sidebar(reduceMotion: reduceMotion) : nil),
                claim: sidebarDragClaim,
                // A drag that starts on a swipeable row is the row's (its actions), not the
                // sidebar's; nor while a row's actions are open or moving.
                mayDragClosed: { !rowSwipes.isEngaged && !rowSwipes.startsOnRow(at: $0) },
                setShown: { setSidebarOverlay($0) }))
        )
    }

    private var floatingSidebarTabContent: AnyView {
        switch selectedTab {
        case .agents:
            return agentsBody
        case .settings:
            return AnyView(
                VStack(spacing: 0) {
                    SectionTopBar(title: "Settings") {
                        hideSidebarButton
                        pinSidebarButton
                        promptLogButton(identifier: "settings-prompt-log-button")
                    }
                    settingsIndex   // the section index; each jumps the detail pane
                }
            )
        case .gram:
            // Gram's Inbox/Saved selector belongs in THIS panel, beside the section
            // picker, the same way the agents list does.
            return AnyView(gramSidebar)
        }
    }

    /// Trailing-edge drag handle for the floating sidebar: 6 pt hit strip on pointer (22 pt on
    /// touch), 2 pt `brand` glow while hovered or dragged, double-tap resets to 400 pt.
    private func sidebarResizeHandle(in geometry: GeometryProxy) -> some View {
        let inset = Self.sidebarInset
        let panelWidth = effectiveSidebarWidth(in: geometry)
        let cornerInset = inset + DesignTokens.Radius.group
        let onMac = ProcessInfo.processInfo.isiOSAppOnMac
        let hitWidth = Self.sidebarHandleHitWidth
        let active = sidebarResizerHovered || draggingSidebarWidth != nil

        return ZStack {
            RoundedRectangle(cornerRadius: DesignTokens.Size.focusRing / 2, style: .continuous)
                .fill(Palette.brand)
                .frame(width: DesignTokens.Size.focusRing)
                .opacity(active ? 0.85 : 0)
                .animation(AppMotion.fade(reduceMotion: reduceMotion, duration: 0.15), value: active)
                .allowsHitTesting(false)
        }
        .frame(width: hitWidth)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .background { if !onMac { ColumnResizePointer() } }
        .onHover { sidebarResizerHovered = $0 }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($draggingSidebarWidth) { value, live, _ in
                    guard abs(value.translation.width) >= 1 || live != nil else { return }
                    live = draggedSidebarWidth(value.translation.width, in: geometry)
                }
                .onEnded { value in
                    guard abs(value.translation.width) >= 1 else { return }
                    sidebarWidth = Double(draggedSidebarWidth(value.translation.width, in: geometry))
                }
        )
        .simultaneousGesture(TapGesture(count: 2).onEnded { resetSidebarWidth() })
        .padding(.vertical, cornerInset)
        .ignoresSafeArea(.container, edges: [.top, .bottom, .leading])
        .offset(x: inset + panelWidth - hitWidth / 2)
        .opacity(sidebarMinimized ? 0 : 1)
        .allowsHitTesting(!sidebarMinimized)
        .accessibilityElement()
        .accessibilityIdentifier("sidebar-resize-handle")
        .accessibilityLabel("Resize sidebar")
        .accessibilityValue("\(Int(panelWidth.rounded())) points")
        .accessibilityHint("Drag to resize the sidebar. Double-tap to reset to 400 points.")
        .accessibilityAdjustableAction { direction in
            let current = effectiveSidebarWidth(in: geometry)
            switch direction {
            case .increment:
                sidebarWidth = Double(min(clampedSidebarWidth(current + 10), maxSidebarWidth(in: geometry)))
            case .decrement:
                sidebarWidth = Double(clampedSidebarWidth(current - 10))
            @unknown default:
                break
            }
        }
        .accessibilityAction { resetSidebarWidth() }
        .accessibilityHidden(sidebarMinimized)
    }

    /// Round glass "Show sidebar" button at the leading end of the detail header, inserted as
    /// the floating panel slides out.
    private func showSidebarButton(in geometry: GeometryProxy) -> some View {
        let cornerLeading = windowCornerLeading(in: geometry)
        let leadingPad = cornerLeading > 0
            ? cornerLeading + DesignTokens.Space.stackMedium
            : DesignTokens.Space.screenInset

        return Button { toggleSidebar() } label: {
            Image(systemName: "sidebar.leading")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Palette.text)
                .frame(width: DesignTokens.Size.topBarRow, height: DesignTokens.Size.topBarRow)
                .gramGlass(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PaneHeaderCirclePressStyle())
        .hoverEffect(.highlight)
        .accessibilityLabel("Show sidebar")
        .accessibilityIdentifier("terminal-sidebar-toggle")
        .help("Show sidebar (⌘K)")
        .padding(.leading, leadingPad)
        .padding(.top, DesignTokens.Space.stackSmall)
        .topEdgeClearance(base: DesignTokens.Space.stackSmall, rowHeight: DesignTokens.Size.topBarRow)
    }

    /// The detail column's content, factored out so the rail can sit beside it.
    private var detailColumn: AnyView {
        AnyView(ZStack(alignment: .topLeading) {
                Palette.groundMachine.ignoresSafeArea()
                // One tab tree and one terminal container survive compact/regular changes.
                // Only the surrounding navigation chrome and the Agents list placement vary.
                TabView(selection: tabSelection) {
                    ZStack(alignment: .topLeading) {
                        Group {
                            if hSizeClass == .regular {
                                // The tab paints its own opaque background over the detail
                                // ground, so the field brings that ground under the status bar,
                                // home indicator and side bands itself, or they show black. The
                                // field stays inside the safe area so "Select an agent" keeps the
                                // column's centre (the leading inset lies under the sidebar).
                                SelectAgentPlaceholder(lines: glyphFieldLines, spotlight: glyphFieldSpotlight)
                                    .background { Palette.groundMachine.ignoresSafeArea() }
                            } else {
                                agentsTab
                                    .safeAreaInset(edge: .bottom, spacing: 0) { topicsSwitchNotice }
                                    // Under a front pane the list is covered, not gone: without this
                                    // its rows stayed in the accessibility tree beneath the pane and
                                    // won VoiceOver touches and XCUITest hit tests over the pane's
                                    // own controls ("Open question" under the floating header).
                                    .accessibilityHidden(frontID != nil)
                            }
                        }
                        // Under a fronted pane the list (or the placeholder) is fully covered:
                        // out of the accessibility tree, or its hit test answers for the pane.
                        .accessibilityHidden(frontID != nil)
                        // The tab owns native presentation; the pane tree stays in this
                        // same slot across both size classes and tab switches.
                        PaneKeepAliveContainer(
                            client: client, slots: slots, frontID: frontID,
                            isPresented: selectedTab == .agents,
                            onClose: { frontID = nil; Task { await load() } },
                            onNavigate: { slot, delta in navigate(from: slot, delta: delta) },
                            promptLog: promptLog,
                            promptLogOpener: promptLogOpener,
                            onOpenTerminal: { terminal in
                                open(PaneSlot(paneID: terminal.paneID, title: terminal.label, agent: nil,
                                              initialReply: "", siblings: []))
                            },
                            onOpenVoiceSettings: { openVoiceSettings() },
                            sessionTerminals: sessionTerminals,
                            agentGroups: groups,
                            toolsMachineScope: toolsMachineScope,
                            // While the sidebar floats over the pane, its leading pull strip owns
                            // the window's left edge, so the front pane must not also run EdgeSwipeBack.
                            sidebarOwnsLeadingEdge: hSizeClass == .regular && sidebarOverlays,
                            ordinaryHerdr: isOrdinaryHerdr)
                            .opacity(frontID != nil ? 1 : 0)
                            .offset(x: frontID != nil || reduceMotion || !AppMotion.allowed ? 0 : 40)
                            .allowsHitTesting(frontID != nil)
                            .animation(
                                AppMotion.allowed
                                    ? (reduceMotion ? Animation.easeOut(duration: 0.16) : .easeOut(duration: 0.26))
                                    : nil,
                                value: frontID != nil
                            )
                    }
                    .tag(HomeTab.agents)
                    .tabItem { Label(HomeTab.agents.label, systemImage: HomeTab.agents.icon) }
                    .toolbar(hSizeClass == .regular || frontID != nil ? .hidden : .visible, for: .tabBar)

                    if !isOrdinaryHerdr {
                        GramView(client: client, unread: gramUnread,
                                 showingSaved: $gramShowingSaved,
                                 refreshToken: gramRefreshToken,
                                 readAllToken: gramReadAllToken,
                                 searchText: $gramSearch,
                                 newestToken: gramNewestToken,
                                 roster: orderedSiblings,
                                 promptLog: promptLog,
                                 promptLogOpener: promptLogOpener,
                                 isTabActive: selectedTab == .gram)
                            .safeAreaInset(edge: .bottom, spacing: 0) { phoneTopicsSwitchNotice }
                            .tag(HomeTab.gram)
                            .tabItem { Label(HomeTab.gram.label, systemImage: HomeTab.gram.icon) }
                            .modifier(GramUnreadBadge(unread: gramUnread))
                            .toolbar(hSizeClass == .regular ? .hidden : .visible, for: .tabBar)
                    }

                    SettingsView(
                        mode: .owner(client),
                        agents: agents,
                        host: host,
                        connected: error == nil && !loading,
                        canReconnect: rejectedFingerprint == nil,
                        onReconnect: onReconnect,
                        detail: hSizeClass == .regular ? (settingsAnchor ?? .machines) : nil,
                        routeRequest: settingsRoute,
                        serverUpdate: serverUpdate,
                        promptLog: promptLog,
                        promptLogOpener: promptLogOpener,
                        ordinaryHerdr: isOrdinaryHerdr)
                        .safeAreaInset(edge: .bottom, spacing: 0) { phoneTopicsSwitchNotice }
                        .tag(HomeTab.settings)
                        .badge(settingsBadge)
                        .tabItem { Label(HomeTab.settings.label, systemImage: HomeTab.settings.icon) }
                        .toolbar(hSizeClass == .regular ? .hidden : .visible, for: .tabBar)
                }
                // The bar is only visible in compact, where tab items use the text colour.
                // Regular hides it, and its content keeps the split view's brand tint
                // (Settings actions, Gram controls), as before the tab tree was shared.
                .tint(hSizeClass == .regular ? Palette.brand : Palette.text)
        })
    }

    /// Zero-opacity buttons that exist only to register ⌘K / ⌘/ (and ⌘F on Gram) with the
    /// responder chain.
    private var keyboardShortcuts: some View {
        ZStack {
            Button("Toggle sidebar") { toggleSidebar() }
            .keyboardShortcut("k", modifiers: .command)
            Button("Shortcuts") { showShortcuts = true }
                .keyboardShortcut("/", modifiers: .command)
            // Terminal font zoom (Mac + hardware keyboard). ⌘+ registers from "=" (its
            // unshifted key), ⌘- shrinks, ⌘0 resets — the standard zoom idiom.
            Button("Zoom in") { terminalFontSize = min(terminalFontSize + 1, 24) }
                .keyboardShortcut("=", modifiers: .command)
            Button("Zoom out") { terminalFontSize = max(terminalFontSize - 1, 9) }
                .keyboardShortcut("-", modifiers: .command)
            Button("Reset zoom") { terminalFontSize = 12.5 }
                .keyboardShortcut("0", modifiers: .command)
            // The sidebar owns Gram's ⌘F only at regular width. The compact header
            // registers its own shortcut against the same search state.
            if selectedTab == .gram && hSizeClass == .regular {
                Button("Search Gram") { focusGramSearch() }
                    .keyboardShortcut("f", modifiers: .command)
            }
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The iPad Settings sidebar (proposal B, #572): the root list itself — machine card,
    /// suggestions, Your herd, Preferences with their inline pickers, Help and About — whose
    /// page rows select the detail column's page, the selected one filled `surfaceRaised`.
    private var settingsIndex: some View {
        SettingsView(
            mode: .owner(client),
            agents: agents,
            host: host,
            connected: error == nil && !loading,
            canReconnect: rejectedFingerprint == nil,
            onReconnect: onReconnect,
            serverUpdate: serverUpdate,
            // A page chosen over the pane puts the overlay sidebar away to show it.
            sidebarSelection: Binding(get: { settingsAnchor }, set: {
                settingsAnchor = $0
                setSidebarOverlay(false)
            }),
            ordinaryHerdr: isOrdinaryHerdr)
    }

    /// Gram's sidebar column, as the design draws it: the shared section bar (Back, the small
    /// centred title with the amber unread count, and the sidebar toggle / Read all / Refresh
    /// capsule), a mic-less search field, and the channel's two conversations as Messages rows.
    ///
    /// This is the SAME column the agents list uses. Gram previously drew its own rail inside the
    /// detail pane while this column rendered a blank `Spacer()`, so the reader saw two sidebars
    /// and the left one was empty. Selecting a row writes `gramShowingSaved` and typing writes
    /// `gramSearch`; the page reads both as bindings, so the detail pane filters and swaps in
    /// place with no navigation, and the page shows no search control of its own.
    private var gramSidebar: some View {
        GramUnreadContent(unread: gramUnread) { count in
            VStack(alignment: .leading, spacing: 0) {
                SectionTopBar(title: "Gram", count: count, leading: {
                    SectionBackSlot(.leading) { sectionBackButton }
                }) {
                    hideSidebarButton
                    pinSidebarButton
                    SectionBackSlot(.trailing) { sectionBackButton }
                    promptLogButton(identifier: "gram-prompt-log-button")
                    if !gramShowingSaved, count > 0 {
                        SectionBarButton(icon: "envelope.open", label: "Read all") { gramReadAllToken += 1 }
                    }
                    SectionBarButton(icon: "arrow.clockwise", label: "Refresh") { gramRefreshToken += 1 }
                }
                sidebarSearchField(text: $gramSearch, focus: $gramSearchFocused,
                                   identifier: "gram-search-field", outlined: true)
                    .padding(.top, 2)
                // A conversation chosen over the pane puts the overlay sidebar away to show it.
                GramSidebarConversations(showingSaved: Binding(get: { gramShowingSaved }, set: {
                    gramShowingSaved = $0
                    setSidebarOverlay(false)
                }), unreadCount: count)
                    .padding(.horizontal, 8)
                    .padding(.top, 6)
                Spacer(minLength: 0)
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    /// ⌘F on Gram: the cursor goes to the sidebar search. A collapsed sidebar is opened first;
    /// the focus waits out the panel's slide-in animation, and only lands if the sidebar is still
    /// open on Gram and no newer request or close replaced this one.
    private func focusGramSearch() {
        guard !sidebarVisible else {
            gramSearchFocused = true
            return
        }
        let request = UUID()
        gramSearchFocusRequest = request
        toggleSidebar()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard gramSearchFocusRequest == request else { return }
            gramSearchFocusRequest = nil
            if sidebarVisible && selectedTab == .gram { gramSearchFocused = true }
        }
    }

    /// Gram's two conversations in the sidebar, as Messages rows. "Gram" is the channel: the two
    /// most recent agent senders' avatars, the newest message as the preview and its time, and
    /// the amber dot while anything is unread. "Saved" is the local bookmarks: the newest saved
    /// message and its time. Selecting a row writes `showingSaved`, which the page reads.
    ///
    /// Its own view, observing the two stores itself, so a poll or a bookmark re-renders these
    /// two rows rather than the whole home view.
    private struct GramSidebarConversations: View {
        @Binding var showingSaved: Bool
        let unreadCount: Int
        @ObservedObject private var inboxStore = GramInboxStore.shared
        @ObservedObject private var savedStore = SavedGramStore.shared

        var body: some View {
            let messages = inboxStore.inbox.messages   // newest first
            let senders = Self.recentAgentSenders(in: messages)
            let newestSaved = savedStore.saved.first   // newest first
            VStack(spacing: 2) {
                conversation(identifier: "gram-conversation-gram", selected: !showingSaved,
                             select: { showingSaved = false }) {
                    GramConversationRow(
                        title: "Gram",
                        avatarNames: senders,
                        // No agent has written yet: the channel's own symbol in place of faces.
                        systemImage: senders.isEmpty ? "bubble.left.and.bubble.right.fill" : nil,
                        preview: messages.first.map { Self.preview(of: $0) } ?? AttributedString(),
                        time: messages.first?.createdAt,
                        unread: unreadCount > 0,
                        selected: !showingSaved)
                }
                conversation(identifier: "gram-conversation-saved", selected: showingSaved,
                             select: { showingSaved = true }) {
                    GramConversationRow(
                        title: "Saved",
                        avatarNames: [],
                        systemImage: "bookmark.fill",
                        preview: newestSaved.map { Self.preview(of: $0) }
                            ?? AttributedString("No saved messages yet"),
                        time: newestSaved?.createdAt,
                        unread: false,
                        selected: showingSaved)
                }
            }
        }

        /// The row as a plain button carrying the id tests and VoiceOver use, with the
        /// selected trait on the current conversation.
        private func conversation<Row: View>(identifier: String, selected: Bool,
                                             select: @escaping () -> Void,
                                             @ViewBuilder row: () -> Row) -> some View {
            Button(action: select, label: row)
                .buttonStyle(.plain)
                .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DesignTokens.Radius.selection, style: .continuous))
                .hoverEffect(.highlight)
                .accessibilityIdentifier(identifier)
                .accessibilityAddTraits(selected ? .isSelected : [])
        }

        /// The two most recent distinct agents that wrote, by bare name, newest first.
        private static func recentAgentSenders(in messages: [GramMessage]) -> [String] {
            var names: [String] = []
            for message in messages where message.isFromAgent {
                let name = message.senderAgentName
                if !names.contains(name) { names.append(name) }
                if names.count == 2 { break }
            }
            return names
        }

        /// "You: **vetrina** great, ship it." for the owner's posts (the addressee in bold;
        /// a shared-queue post has none), "clientloop: Scaffold is up…" for an agent's.
        private static func preview(of message: GramMessage) -> AttributedString {
            let body = summary(message.text, fileName: message.attachmentPreview)
            guard !message.isFromAgent else {
                return AttributedString("\(message.senderAgentName): \(body)")
            }
            var line = AttributedString("You: ")
            if let to = message.to {
                var name = AttributedString(GramMessage.agentName(from: to))
                name.inlinePresentationIntent = .stronglyEmphasized
                line += name
                line += AttributedString(" ")
            }
            line += AttributedString(body)
            return line
        }

        /// A saved copy keeps the sender as displayed (`hetzner-1/clientloop`); the row shows
        /// the bare name, like the channel row.
        private static func preview(of saved: SavedGram) -> AttributedString {
            let body = summary(saved.text, fileName: saved.attachmentPreview)
            let sender = saved.fromAgent ? GramMessage.agentName(from: saved.from) : "You"
            return AttributedString("\(sender): \(body)")
        }

        /// The message as one line of prose: fences dropped (their code kept), runs of
        /// whitespace and newlines collapsed. A file with no caption reads as its name (an
        /// expired one as "<name> (expired)").
        private static func summary(_ text: String, fileName: String?) -> String {
            let pieces = GramText.segments(text).map { segment -> String in
                switch segment {
                case .text(let prose): return prose
                case .code(let code, _): return code
                }
            }
            let flat = pieces.joined(separator: " ")
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            return flat.isEmpty ? (fileName ?? "") : flat
        }
    }

    private var hideSidebarButton: some View {
        SectionBarButton(icon: "sidebar.leading", label: "Hide sidebar",
                         identifier: "terminal-sidebar-toggle", help: "Hide sidebar (⌘K)",
                         action: toggleSidebar)
    }
    /// The sections as the iPhone tab bar, at the bottom of the sidebar (#360): the same
    /// items, `.fill` symbols, 10 pt labels, white selected tab (`.tint(Palette.text)` on
    /// iPhone) and the system red Gram count. iPadOS has no system tab bar inside a split
    /// view's sidebar column, so it is drawn to the iPhone bar's metrics: 62 pt tall,
    /// 31 pt corners, 14 pt from the column's sides.
    ///
    /// Liquid Glass (owner 2026-10-05): on iPadOS 26 / macOS 26 the bar uses `gramGlass`,
    /// the same material as the header capsules, and the selected pill slides between tabs.
    /// The list scrolls underneath (the bar is a safe-area inset), which is what the glass
    /// shows. It follows the sidebar's width but never grows past `sidebarTabBarMaxWidth`,
    /// centred, so a wide sidebar doesn't stretch it.
    private var sidebarTabBar: some View {
        GramUnreadContent(unread: gramUnread) { count in
            HStack(spacing: 0) {
                ForEach(visibleTabs, id: \.self) { tab in
                    sidebarTabItem(tab, badge: tabBadgeCount(for: tab, gram: count))
                }
            }
        }
        .animation(AppMotion.sidebar(reduceMotion: reduceMotion), value: selectedTab)
        .padding(4)
        .frame(height: DesignTokens.Size.tabBar)
        .gramGlass(Capsule())
        .frame(maxWidth: Self.sidebarTabBarMaxWidth)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 14).padding(.bottom, DesignTokens.Space.stackLarge).padding(.top, DesignTokens.Space.stackSmall)
    }

    /// About three iPhone tab items wide; the sidebar ranges 320-460 pt.
    private static let sidebarTabBarMaxWidth: CGFloat = DesignTokens.Size.tabBarMaxWidth

    /// Selects a section. Gram tapped while it is already selected goes to its newest message
    /// (`gramNewestToken`): the feed is oldest-first, so "back to the start" is its BOTTOM.
    private func select(_ tab: HomeTab) {
        if tab == .gram, selectedTab == .gram { gramNewestToken += 1 }
        selectedTab = tab
    }

    /// Switches to Settings › Voice from an active pane (works in both compact and regular).
    private func openVoiceSettings() {
        settingsAnchor = .voice
        // At regular width the anchor alone selects the page; a route would wait there and
        // open Voice when the window next became compact.
        settingsRoute = hSizeClass == .regular ? nil : SettingsRouteRequest(section: .voice)
        selectedTab = .settings
        setSidebarOverlay(false)
    }

    /// The phone's tab bar selection, through `select`: the TabView sets it again with the
    /// selected tab when that tab is tapped, which is how a re-tap of Gram is seen. Gram's
    /// feed opts out of the tab bar's own scroll-to-top (see `WindowedBottomFeed`); Agents
    /// and Settings keep it. Also updates the overlay sidebar state for a later return to full
    /// width: out for Settings, whose sections are listed in it, and put away over Gram.
    private var tabSelection: Binding<HomeTab> {
        Binding(get: { selectedTab }, set: {
            select($0)
            setSidebarOverlay(overlayShowsByDefault || $0 == .settings)
        })
    }

    private func sidebarTabItem(_ tab: HomeTab, badge: Int) -> some View {
        let selected = selectedTab == tab
        return Button {
            guard !sidebarDragClaim.suppressesTap else { return }
            if !selected { AppHaptics.selection() }
            select(tab)
        } label: {
            VStack(spacing: 1) {
                Image(systemName: tab.icon)
                    .environment(\.symbolVariants, .fill)
                    .font(.system(size: 21, weight: .medium))
                    .frame(height: 28)
                    .overlay(alignment: .topTrailing) { tabBadge(badge).offset(x: 12, y: -3) }
                Text(tab.label).font(.system(size: DesignTokens.Text.TabLabel.size,
                                             weight: DesignTokens.Text.TabLabel.weight))
            }
            .foregroundStyle(selected ? Palette.text : Palette.textDim)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                // One pill, moved between tabs, so a selection change slides instead of blinking.
                if selected {
                    Capsule().fill(Color.white.opacity(0.12))
                        .matchedGeometryEffect(id: "sidebar-tab-selection", in: sidebarTabSelection)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(tab.label)
        .accessibilityValue(badgeValue(tab, badge))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// The system tab badge: a red capsule with the count, as `.badge` draws on iPhone.
    private func tabBadge(_ count: Int) -> some View {
        ZStack {
            if count > 0 {
                Text(count > 99 ? "99+" : "\(count)")
                    .font(.system(size: DesignTokens.Text.BadgeCount.size,
                                  weight: DesignTokens.Text.BadgeCount.weight)).monospacedDigit()
                    .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .frame(minWidth: 18, minHeight: 18)
                    .background(Capsule().fill(Color(uiColor: .systemRed)))
                    .transition(AppMotion.badgeTransition(reduceMotion: reduceMotion))
                    .accessibilityHidden(true)
            }
        }
        .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: count)
    }

    /// Pins the sidebar beside the page where it would otherwise float over it.
    @ViewBuilder private var pinSidebarButton: some View {
        if sidebarPinOffered {
            SectionBarButton(icon: sidebarPinned ? "pin.fill" : "pin",
                             label: sidebarPinned ? "Unpin sidebar" : "Pin sidebar",
                             identifier: "sidebar-pin-toggle",
                             help: sidebarPinned ? "Let the sidebar float over the page" : "Keep the sidebar beside the page",
                             action: {
                                 if !sidebarPinned { sidebarMinimized = false }
                                 sidebarPinned.toggle()
                             })
        }
    }

    /// Puts the sidebar over the pane or beside it, as the window and the pin say.
    private func updateSidebarPlacement(in window: CGSize) {
        let floats = SidebarSlide.overlays(in: window)
        let canPin = SidebarSlide.canPin(in: window)
        sidebarPinOffered = floats && canPin
        let overlays = floats && !(sidebarPinned && canPin)
        guard sidebarOverlays != overlays else { return }
        sidebarOverlays = overlays
        sidebarOverlayOpen = overlays && overlayShowsByDefault
    }

    /// Collapses or expands the floating sidebar with `AppMotion.sidebar` (`smooth(0.3)`,
    /// honouring Reduce Motion). Only explicit user actions change the persisted choice.
    /// Over the pane (`sidebarOverlays`) it brings the overlay out or puts it away instead,
    /// leaving the remembered choice for wide windows alone.
    private func toggleSidebar() {
        if hSizeClass == .regular && sidebarOverlays {
            setSidebarOverlay(!sidebarOverlayOpen)
            return
        }
        withAnimation(AppMotion.sidebar(reduceMotion: reduceMotion)) {
            sidebarMinimized.toggle()
        }
    }

    /// Brings the overlay sidebar out or puts it away with `AppMotion.sidebarOverlay`. No effect
    /// while the sidebar stands beside the pane.
    private func setSidebarOverlay(_ open: Bool) {
        guard sidebarOverlays, sidebarOverlayOpen != open else { return }
        withAnimation(AppMotion.sidebarOverlay(reduceMotion: reduceMotion)) {
            sidebarOverlayOpen = open
        }
    }

    /// Resets the floating sidebar width to the default 400 pt on double-tap of the resize handle.
    private func resetSidebarWidth() {
        withAnimation(AppMotion.fade(reduceMotion: reduceMotion, duration: 0.15)) {
            sidebarWidth = Double(DesignTokens.Size.sidebarDefault)
        }
    }

    /// The count a section's tab carries: Gram's unread messages, Settings' herdr update.
    private func tabBadgeCount(for tab: HomeTab, gram: Int) -> Int {
        switch tab {
        case .gram: return gram
        case .settings: return settingsBadge
        case .agents: return 0
        }
    }

    private func badgeValue(_ tab: HomeTab, _ badge: Int) -> String {
        guard badge > 0 else { return "" }
        return tab == .settings ? "\(badge) update" : "\(badge) unread"
    }

    private struct GramUnreadContent<Content: View>: View {
        @ObservedObject var unread: GramUnreadTracker
        private let content: (Int) -> Content

        init(unread: GramUnreadTracker, @ViewBuilder content: @escaping (Int) -> Content) {
            self.unread = unread
            self.content = content
        }

        var body: some View { content(unread.count) }
    }

    private struct GramUnreadBadge: ViewModifier {
        @ObservedObject var unread: GramUnreadTracker

        func body(content: Content) -> some View {
            content.badge(unread.count == 0 ? nil : Text("\(unread.count)"))
        }
    }

    var body: some View {
        let _ = HangWatch.trace("home", id: "", [
            "overlays": sidebarOverlays, "pinned": sidebarPinned, "overlayOpen": sidebarOverlayOpen,
            "minimized": sidebarMinimized, "width": sidebarWidth, "front": frontID,
            "covered": panesCovered, "slots": slots.count,
            "header": agentsHeaderHeight])
        #if DEBUG
        let _ = RosterRenderCounts.recordHome()
        #endif
        // Observe the text-size setting so the home re-renders at the new
        // `Typography.scale` on change (identity unchanged → @State preserved).
        let _ = uiFontScale
        let _ = touchRedrawTick
        return adaptiveLayout
        #if DEBUG
        .overlay(alignment: .topLeading) {
            if ScreenshotMock.mode != nil { StatusMotionProbe() }
        }
        .onAppear {
            guard ScreenshotMock.mode == .resize, slots.isEmpty else { return }
            let fixtures = TerminalInteractionHarness.agents
            for fixture in fixtures.reversed() {
                open(PaneSlot(paneID: fixture.paneID, title: fixture.displayName,
                              agent: fixture, initialReply: "", siblings: fixtures))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TerminalInteractionHarness.navigateNotification)) { note in
            guard ScreenshotMock.mode == .resize else { return }
            if note.object as? String == "close" {
                if let frontID { slots.removeAll { $0.paneID == frontID } }
                frontID = slots.last?.paneID
            } else if let slot = slots.first(where: { $0.paneID != frontID }) {
                open(slot)
            }
        }
        #endif
        // The Topics switch result's one clock, on the root so no tab or column owns it.
        .task(id: topicsSwitchSighting) { await expireTopicsSwitchResult() }
        // Connect-scoped lifecycle, attached to the PERSISTENT ROOT, not a tab: a
        // TabView re-runs a tab's .task / .onAppear every time that tab re-appears, so
        // keeping these here fires load / fork-probe / first-run / deep-links ONCE per
        // connect (this view is .id(session)-scoped) rather than on every tab switch —
        // which otherwise probed again and cancelled an in-flight load.
        //
        // Load the agent list on connect, then keep it LIVE with a periodic refresh.
        // Without the poll the list was fetched only once per connect (plus after a
        // local spawn / close), so a server-side change — a new agent, a
        // working → needs-you → exit transition, an agent that died — stayed invisible
        // until the user reconnected to force a fresh load. agent.list is small JSON
        // (cheap, unlike a screen fetch), and load() is stale-while-revalidate: a
        // failed refresh keeps the last-good list rather than blanking it, and the
        // spinner shows only while the list is empty. Still one .task, .id(session)-
        // scoped, so tab switches never restart or duplicate it.
        //
        // While the live status stream below is open, rows update from its events and
        // this loop only re-fetches once the backstop interval has passed since the
        // last load that published (event-driven reloads count; a failed load does
        // not, so the next tick retries it). The tick itself stays at the poll
        // interval, so a dropped stream falls back to the 5 s cadence on the next tick
        // rather than after a full backstop. Without the stream this is the plain
        // 5 s poll it always was.
        .task {
            await load()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: agentListPollIntervalNanoseconds)
                if liveEvents.backstop.isDue(
                    streaming: liveEvents.streaming,
                    interval: .nanoseconds(Int64(agentListBackstopIntervalNanoseconds)),
                    now: .now) {
                    await load(coalesce: true)
                }
                // EVERY POLL, not only on a change. Recovery after the reader swipes
                // the banner away cannot hang off `.onChange(of: fullList)` below: that
                // fires when the roster MOVES, which is exactly what a blocked agent
                // waiting for an answer does not do. `recoverIfEnded` mints only when
                // nothing is live and pushes no content otherwise, so a stable roster
                // costs one predicate per poll rather than an ActivityKit update.
                LiveActivityController.shared.recoverIfEnded(
                    LiveActivityController.state(from: fullList)
                )
            }
        }
        // The roster menus' daemon actions, on the current client (see `menuAction`).
        .onChange(of: menuAction) { _, action in
            guard let action else { return }
            menuAction = nil
            Task { await run(action) }
        }
        // DEBUG mock knob: a home redraw at every touch-down (DebugTouchRedraw).
        .onAppear { DebugTouchRedraw.installIfEnabled() }
        .onReceive(NotificationCenter.default.publisher(for: DebugTouchRedraw.touchDown)) { _ in
            touchRedrawTick &+= 1
        }
        // The live status stream (herdr events v2): one all-panes `events.subscribe`
        // held while the app is not backgrounded and the daemon advertises
        // `events_v2`. Keyed on both, so backgrounding cancels the task, which closes
        // the SSH channel, and returning reopens it; leaving the view cancels it too.
        .task(id: liveEventsSupported && scenePhase != .background
              ? 1 + (backgroundWorkSupported ? 2 : 0) + (hibernationSupported ? 4 : 0) : 0) {
            guard liveEventsSupported, scenePhase != .background else { return }
            await runLiveEvents()
        }
        // Ambient unread-gram poll for the tab badge, running ONLY while the Gram
        // tab is not showing — GramView keeps its own 6s poll while visible and
        // writes the count on load / mark-read. Keyed on selectedTab so it
        // restarts on tab change and idles on Gram: exactly one poller is live.
        .task(id: selectedTab) {
            guard selectedTab != .gram else { return }
            // The digest of the last answer. Reset on every restart of this task, so the
            // first poll after a tab change always carries a count.
            var digest: String?
            while !Task.isCancelled {
                // `limit: 1` plus the digest: the badge needs only the count. A paging
                // daemon reports `unread_count` over the whole store with one message, and
                // "unchanged" (a few hundred bytes) while it stays the same, instead of
                // every unread message (180 KB at ~870 messages) every 15 s on the pipe
                // the agent list shares. A daemon without paging ignores both fields and
                // answers with every unread message, which is the count
                // (`unreadBadgeCount`), as before.
                if let answer = try? await client.gramList(unreadOnly: true, ifUnchangedDigest: digest, limit: 1) {
                    if let count = answer.unreadBadgeCount {
                        gramUnread.count = count
                        digest = answer.digest
                    }
                }
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
        // Keep the session Live Activity (#90) in step with the herd: push a fresh
        // summary whenever the derived list changes, and once on appear so a
        // freshly-connected session reflects its agents right away. A no-op when the
        // user has Live Activities off — the controller guards that.
        .onChange(of: fullList, initial: true) { _, list in
            guard !isDemo else { return }
            LiveActivityController.shared.update(LiveActivityController.state(from: list))
            if !list.rows.isEmpty { UsagePingLaunch.firstStep(.agentSeen) }
        }
        .onAppear {
            guard !isDemo else { return }
            sessionTerminals.attach(hostKey: hostKey, isDefaultSession: session == nil)
        }
        .onAppear {
            guard !isDemo else { return }
            seedFromSessionCache()
            seedFromContentCache()
        }
        .task {
            guard !isDemo else { return }
            await watchSessions()
        }
        // Prompt history: initial fetch, live `prompt_log.changed` stream, and 30 s backstop poll.
        .task(id: scenePhase != .background) {
            guard !isDemo, scenePhase != .background else { return }
            await promptLog.start(client: client, localLabel: host.isEmpty ? "This machine" : host,
                                  peers: PeerSummary.peerSummaries(from: agents), includeGuests: promptLogIncludeGuests)
            // A failed capability ping is not a "no": the live loop's backstop asks again.
            guard promptLog.maySupport, !Task.isCancelled else { return }
            await promptLog.runLiveLoop(client: client)
        }
        .onChange(of: promptLogIncludeGuests) { _, includeGuests in
            Task {
                await promptLog.setIncludeGuests(includeGuests, client: client)
            }
        }
        .onChange(of: PeerSummary.peerSummaries(from: agents)) { _, summaries in
            Task { await promptLog.peersChanged(summaries, client: client) }
        }
        // First launch: show the gestures tutorial once — but NOT over a pending push
        // deep-link (openGramIfPending / applyDeepLink would dismiss it to show Gram or
        // the pane, wasting the one-shot). Burn the seen-flag ONLY when we present.
        .onAppear {
            if shouldShowFirstRunGesturesHelp,
                !hasSeenGesturesHelp,
                activeCover == nil,
                !push.pendingGram,
                push.pendingPaneID == nil
            {
                hasSeenGesturesHelp = true
                activeCover = .gestures
            }
        }
        // A push tapped while already loaded deep-links immediately, regardless of the
        // selected tab (open() selects Agents); the cold-launch / just-loaded case is
        // handled at the end of load().
        .onChange(of: push.pendingPaneID) { _, newValue in if newValue != nil { applyDeepLink() } }
        // Voice commands name agents from what this home shows (Settings › Voice lists them too).
        // A capture acts only in the machine and session it started in (`voiceScope`).
        .onChange(of: displayedRoster.agents) { _, agents in
            VoiceCommandCenter.shared.updateRoster(agents, scope: voiceScope)
        }
        .onChange(of: voiceScope) { _, scope in
            VoiceCommandCenter.shared.updateRoster(displayedRoster.agents, scope: scope)
        }
        // Not connected, no agents to name; a cover that hid the home re-adds them on return.
        .onAppear { VoiceCommandCenter.shared.updateRoster(displayedRoster.agents, scope: voiceScope) }
        .onDisappear { VoiceCommandCenter.shared.clearRoster() }
        .onChange(of: push.pendingGram) { _, newValue in if newValue { openGramIfPending() } }
        // ONE item-based sheet, not two stacked isPresented presentations (stacked
        // presentation modifiers on a single view are historically fragile). A SHEET
        // (not a full-screen cover) so it presents bottom-up and swipe-down dismisses
        // it — the header close buttons still work too. onDismiss applies a queued
        // open AFTER the sheet is fully gone.
        .sheet(item: $activeCover, onDismiss: {
            // A just-spawned pane wins the foreground: open it and DON'T let a racing
            // gram push immediately drop it (the push stays pending — its notification
            // is still there — so the new agent's terminal is not yanked away). Else
            // apply any deferred gram tap now that the sheet is fully gone.
            if let slot = pendingOpenSlot {
                pendingOpenSlot = nil
                open(slot)
            } else {
                openGramIfPending()
            }
        }) { cover in
            Group {
                switch cover {
                case .newAgent:
                    NewAgentView(
                        client: client,
                        // Spawn done: queue the new pane, then dismiss the sheet; the
                        // onDismiss opens the pane with the task pre-filled.
                        onStarted: { paneID, name, task in
                            pendingOpenSlot = PaneSlot(paneID: paneID, title: name, agent: nil,
                                                       initialReply: task, siblings: [])
                            activeCover = nil
                        },
                        onCancel: { activeCover = nil })
                case .gestures:
                    GesturesHelpView(onClose: { activeCover = nil })
                }
            }
            // Full-height bottom-up sheet with a grabber, so swipe-down closes it.
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .coversChat(activeCover != nil)
        .onChange(of: agents, initial: true) { _, roster in
            avatars.client = client
            avatars.update(agents: roster)
            // Prompt history's auto-read resolves each prompt's agent through the roster.
            // Held by the store, not passed to the mounted panes: a roster in their inputs
            // re-rendered every hidden pane on every publication.
            promptLog.updateRoster(roster)
            wakeStore.sync(agents: roster)
            paneAgentStore.sync(agents: roster)
            groups.attach(client: client, host: hostKey)
        }
        .environment(avatars)
        .environment(wakeStore)
        .environment(paneAgentStore)
        // Also on every return to the app: herdr may have been updated or restarted meanwhile.
        .task(id: scenePhase == .active) {
            if serverUpdate == nil || scenePhase == .active { attachServerUpdate() }
        }
        // An update landed: the new server may support what the old one didn't (folders,
        // avatars, …). Ask it again instead of keeping the old answer for this home's life.
        .onChange(of: serverUpdate?.completedUpdates ?? 0) { _, _ in
            checkedSessionTransferCapability = false
            Task { await load() }
        }
        .onPreferenceChange(ChatCoveredKey.self) { panesCovered = $0 }
        .transformEnvironment(\.chatCoveredAbove) { [panesCovered] in $0 = $0 || panesCovered }
    }

    /// The herdr update for this machine (herdrup#565), kept across reconnects by host and
    /// session, since an update's handoff drops the connection this home was built on. A guest
    /// never gets here (`GuestHomeView`), and a non-owner is refused by the server.
    private func attachServerUpdate() {
        let key = "\(hostKey)#\(session ?? "")"
        #if DEBUG
        // Screenshot fixtures are drawn without the card, except the update and ordinary-herdr mocks.
        if let mock = ScreenshotMock.mode {
            guard mock == .serverUpdate || mock == .ordinaryHerdr else { return }
            if serverUpdate == nil { ServerUpdateModel.reset(host: key) }
            let model = ServerUpdateModel.forHost(key, displayName: host)
            if mock == .serverUpdate {
                model.follower = ServerUpdateMock.follower
                model.refreshInterval = ServerUpdateMock.refreshInterval
            } else {
                model.ordinaryHerdr = isOrdinaryHerdr
            }
            serverUpdate = model
            model.attach(client: client)
            return
        }
        #endif
        let model = ServerUpdateModel.forHost(key, displayName: host)
        model.ordinaryHerdr = isOrdinaryHerdr
        serverUpdate = model
        model.attach(client: client)
    }

    /// The Settings tab's "1": a herdr update to look at.
    private var settingsBadge: Int { serverUpdate?.showsBadge == true ? 1 : 0 }

    /// The Topics switch notice, 12 pt above the tab bar (owner picks 2026-11-24 item 16). A
    /// bottom safe-area inset, not an overlay: on iPad it stacks over the sidebar's section bar,
    /// on iPhone over the system tab bar in the Agents, Gram and Settings tabs, so those lists end
    /// above it and its height is reserved while it shows. "Topics will turn on when X finishes."
    /// · Cancel: the agent's current state drops the switch herdr holds (as the row menu's
    /// Cancel pending switch). Every copy only draws `topicsSwitchStatus`; the home alone clears
    /// a result (`expireTopicsSwitchResult`).
    private var topicsSwitchNotice: some View {
        TopicsSwitchBanner(status: topicsSwitchStatus) { scheduled in
            let request = TopicsSwitchRequest(paneID: scheduled.paneID, title: scheduled.title,
                                              enabled: !scheduled.enabled, cancelsPending: true)
            Task { await cancelPendingTopicsSwitch(request) }
        }
    }

    /// The notice inside a phone tab, above the system tab bar; regular widths show it in the
    /// sidebar instead.
    @ViewBuilder
    private var phoneTopicsSwitchNotice: some View {
        if hSizeClass != .regular { topicsSwitchNotice }
    }

    /// Where a copy of the Topics switch notice is in sight.
    private enum TopicsSwitchNoticeHost: Hashable {
        /// The expanded sidebar, at regular widths.
        case sidebar
        /// A phone tab.
        case tab(HomeTab)
    }

    /// A switch status and the notice that shows it: the key of the result's clock.
    private struct TopicsSwitchSighting: Equatable {
        let status: TopicsSwitchStatus
        let host: TopicsSwitchNoticeHost
    }

    /// The status and where it is in sight; nil while nothing shows a notice: no status, the
    /// folded rail at regular widths, a terminal fronted over the Agents tab, the app inactive.
    private var topicsSwitchSighting: TopicsSwitchSighting? {
        guard let status = topicsSwitchStatus, scenePhase == .active else { return nil }
        if hSizeClass == .regular {
            return sidebarVisible ? TopicsSwitchSighting(status: status, host: .sidebar) : nil
        }
        if selectedTab == .agents && frontID != nil { return nil }
        return TopicsSwitchSighting(status: status, host: .tab(selectedTab))
    }

    /// The one owner of a switch result's lifetime, keyed on `topicsSwitchSighting`: a result
    /// stays 6 s in sight of one notice. A new result or another host (a tab change, the sidebar
    /// unfolding, the terminal closing) starts the clock again; with no notice in sight there is
    /// no clock, so a result is never cleared unseen. A cancelled wait clears nothing: it means
    /// the status or its host changed, and the next run decides.
    private func expireTopicsSwitchResult() async {
        guard let sighting = topicsSwitchSighting, !sighting.status.isWorking else { return }
        do { try await Task.sleep(for: .seconds(6)) } catch { return }
        if topicsSwitchStatus == sighting.status { topicsSwitchStatus = nil }
    }

    /// The per-agent action presenters — the Restart / Swap-subscription confirmation dialogs and the
    /// Rename sheet — applied to BOTH `agentsTab` (iPhone) and `iPadLayout` (iPad/Mac). The shared
    /// `agentList` context menus set `restartCandidate` / `swapCandidate` / `renameTarget`; these
    /// presenters used to live only on the iPhone tab, so on iPad and Mac the menu actions set state
    /// nothing observed and rename/restart/swap were silent no-ops.
    @ViewBuilder
    private func agentActions<Content: View>(_ content: Content) -> some View {
        folderActions(content)
            .confirmationDialog(
                topicsSwitchCandidate.map { TopicsSwitchRequest.title($0) } ?? "",
                isPresented: $topicsSwitchCandidate.isPresent(),
                titleVisibility: .visible,
                presenting: topicsSwitchCandidate
            ) { request in
                if request.busy {
                    // The agent is working: by default herdr waits for its turn to end. An older
                    // herdr (no `agent_topics_switch_when_idle`) ignores `when_idle` and restarts
                    // at once, so it is never offered there.
                    if topicsSwitchWhenIdleSupported {
                        Button("Switch when it's done") {
                            Task { await switchTopics(request, whenIdle: true) }
                        }
                        .keyboardShortcut(.defaultAction)
                    }
                    Button("Switch now", role: .destructive) {
                        Task { await switchTopics(request, whenIdle: false) }
                    }
                } else {
                    // Idle: `when_idle` is harmless and covers the agent starting a turn meanwhile.
                    Button(request.enabled ? "Restart with topics" : "Restart without topics") {
                        Task { await switchTopics(request, whenIdle: true) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                Text(TopicsSwitchRequest.message(request))
            }
            .coversChat(topicsSwitchCandidate != nil)
            .confirmationDialog(
                "Restart agent?",
                isPresented: $restartCandidate.isPresent(),
                presenting: restartCandidate
            ) { row in
                Button("Restart", role: .destructive) {
                    let target = row.info.paneID
                    let title = row.title
                    Task {
                        await perform(verb: "restart", title: title) {
                            try await client.restartAgent(target: target)
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Interrupts current turn; session resumes.")
            }
            .coversChat(restartCandidate != nil)
            .confirmationDialog(
                stopCandidate.map { "Stop \($0.title)?" } ?? "Stop agent?",
                isPresented: $stopCandidate.isPresent(),
                titleVisibility: .visible,
                presenting: stopCandidate
            ) { row in
                Button("Stop agent", role: .destructive) { menuAction = .stop(row) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Closes its pane and ends the turn. Start again to resume.")
            }
            .coversChat(stopCandidate != nil)
            .confirmationDialog(
                archiveCandidate.map { "Archive \($0.title)?" } ?? "Archive agent?",
                isPresented: $archiveCandidate.isPresent(),
                titleVisibility: .visible,
                presenting: archiveCandidate
            ) { row in
                Button("Archive") { menuAction = .archive(row) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Closes pane; session stays in Archived.")
            }
            .coversChat(archiveCandidate != nil)
            .confirmationDialog(
                "Swap subscription?",
                isPresented: $swapCandidate.isPresent(),
                presenting: swapCandidate
            ) { cand in
                Button("Swap", role: .destructive) {
                    let target = cand.row.info.paneID
                    let title = cand.row.title
                    let accountID = cand.account.id
                    Task {
                        await perform(verb: "swap", title: title) {
                            try await client.restartAgent(target: target, account: accountID)
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { cand in
                Text("Restarts on \(cand.account.label), interrupting current turn.")
            }
            .coversChat(swapCandidate != nil)
            .sheet(item: $renameTarget) { target in
                renameSheet(for: target)
            }
            .coversChat(renameTarget != nil)
            .sheet(item: $avatarRow) { row in
                AgentAvatarSheet(agent: row.info, name: row.title,
                                 badge: row.info.isUnreachable ? .offline : AgentAvatarBadge(row.group),
                                 badgeLabel: row.info.isUnreachable ? "offline" : row.group.label)
            }
            .coversChat(avatarRow != nil)
            .sheet(item: $transferCandidate) { candidate in
                AgentSessionTransferSheet(
                    client: client,
                    agent: candidate.row.info,
                    title: candidate.row.title,
                    source: candidate.source,
                    target: candidate.target,
                    accounts: accounts,
                    onRefresh: { Task { await load() } }
                )
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
            }
            // On iPad and Mac these present beside (and over) the pane in the detail column;
            // each presenter reports its own presentation (`coversChat`).
            .coversChat(transferCandidate != nil)
    }

    /// The folder prompts (#552), on both layouts like `agentActions`: the swipe's "Move to
    /// folder" choices, the folder-name field (a new folder, or a rename), and a save that
    /// failed.
    private func folderActions<Content: View>(_ content: Content) -> some View {
        content
            .confirmationDialog("Move to folder", isPresented: $moveCandidate.isPresent(),
                                presenting: moveCandidate) { row in
                moveDialogButtons(row)
            } message: { row in
                Text("Move \(row.title) to a folder")
            }
            .coversChat(moveCandidate != nil)
            .alert(folderNamingTitle, isPresented: $folderNaming.isPresent(), presenting: folderNaming) { naming in
                TextField("Folder name", text: $folderNameText)
                    .accessibilityIdentifier("folder-name-field")
                Button("Cancel", role: .cancel) {}
                Button(folderNamingConfirm(naming)) { commitFolderName(naming) }
            }
            .coversChat(folderNaming != nil)
            .alert("Couldn't save folders", isPresented: $groups.error.isPresent(),
                   presenting: groups.error) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .coversChat(groups.error != nil)
            .sheet(item: $shareFolderCandidate) { target in
                GuestShareSheet(client: client, folder: target.folder, agents: target.agents, asleep: target.asleep)
                    .presentationDetents([.fraction(0.8), .large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(Palette.ground)
                    .presentationCornerRadius(30)
            }
            .coversChat(shareFolderCandidate != nil)
    }

    private var folderNamingTitle: String {
        if case .rename = folderNaming { return "Rename folder" }
        return "New folder"
    }

    private func folderNamingConfirm(_ naming: FolderNaming) -> String {
        if case .rename = naming { return "Rename" }
        return "Create"
    }

    /// The Agents tab: the floating smoked-glass top bar over the agents list (or the
    /// first-load skeleton / error). Terminal is not a tab; it fronts a keep-mounted pane
    /// over the whole TabView.
    private var agentsTab: some View {
        NavigationStack {
            ZStack {
                Palette.ground.ignoresSafeArea()
                agentsBody
            }
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    /// The Agents surface: the roster (or error / first-load skeleton) with the floating
    /// smoked-glass `SectionTopBar` layered cleanly over the top over a subtle `GramGroundFade`.
    /// Shared by `agentsTab` (iPhone) and the `adaptiveLayout` sidebar (iPad / Mac).
    private var agentsBody: AnyView {
        AnyView(ZStack(alignment: .top) {
            Group {
                if let error {
                    VStack(spacing: 0) {
                        errorView(error)
                    }
                    .padding(.top, agentsHeaderHeight)
                    .transition(AppMotion.opacityTransition)
                } else if loading && agents.isEmpty {
                    // Skeleton rows ONLY on a genuine first load (or after reconnect clears
                    // `agents`). A re-entry with data in hand refreshes silently rather
                    // than blanking the still-valid list to placeholders.
                    VStack(spacing: 0) {
                        AgentRowsSkeleton(sidebar: hSizeClass == .regular)
                            .transition(AppMotion.opacityTransition)
                            .accessibilityIdentifier("agents-loading")
                        Spacer()
                    }
                    .padding(.top, agentsHeaderHeight)
                } else {
                    agentList
                        .transition(AppMotion.opacityTransition)
                }
            }
            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: loading && agents.isEmpty)

            header
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if abs(height - agentsHeaderHeight) > 0.5 { agentsHeaderHeight = height }
                }
                .background {
                    GramGroundFade()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .background(alignment: .top) {
                    // Extend solid `ground` upward into the top safe-area band (status bar)
                    // without touching global window coordinates, so scrolled rows never peek
                    // behind the clock on iPhone or full-screen iPad.
                    Color.clear
                        .frame(height: 1)
                        .background(Palette.ground, ignoresSafeAreaEdges: .top)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .accessibilitySortPriority(1)
                .zIndex(1)
        }
        .accessibilityElement(children: .contain))
    }

    /// The rename form for an agent or a terminal. Agent names are coerced to the server grammar
    /// (`AgentName.normalize`) and set daemon-side (`agent.rename`) so they resolve as mention
    /// targets; the list refreshes via `load()`. Terminal names are free-form and dual-written —
    /// `pane.rename` (daemon label, visible in `herdr pane list`) plus the app-local row label.
    @ViewBuilder
    private func renameSheet(for target: RenameTarget) -> some View {
        switch target {
        case .agent(let row):
            RenameSheet(
                title: "Rename agent",
                fieldLabel: "AGENT NAME",
                placeholder: "e.g. planner",
                current: row.info.name ?? "",
                footnote: "Lowercase letters, digits, - and _. Another agent can then read this one by name.",
                normalize: AgentName.normalize
            ) { newName in
                let paneID = row.info.paneID
                let title = row.title
                Task {
                    await perform(verb: "rename", title: title) {
                        try await client.renameAgent(target: paneID, name: newName)
                    }
                    // The server moved its folder membership and star to the new name.
                    await groups.refresh(force: true)
                }
            }
        case .terminal(let terminal):
            RenameSheet(
                title: "Rename terminal",
                fieldLabel: "TERMINAL NAME",
                placeholder: "e.g. build logs",
                current: terminal.label,
                footnote: "Lets agents find this terminal by name.",
                normalize: { $0 }
            ) { newLabel in
                let paneID = terminal.paneID
                Task {
                    do {
                        try await sessionTerminals.renameTerminal(paneID: paneID, to: newLabel, client: client)
                    } catch let e {
                        error = "couldn't rename terminal: \(e)"
                    }
                }
            }
        }
    }

    // MARK: chrome

    private var canSearchAgents: Bool { error == nil && !(loading && agents.isEmpty) }

    /// Opens and focuses the collapsible agent search field (scrolling back to the top if
    /// needed so the field is immediately visible), or closes it and clears the filter.
    private func toggleAgentSearch() {
        if agentSearch.isFieldOpen {
            closeAgentSearch()
        } else {
            withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                agentSearch.isOpen = true
            }
            needsYouSight.scrollToTop()
            agentSearch.requestFocus()
        }
    }

    private func closeAgentSearch() {
        withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
            agentSearch.isOpen = false
            agentSearch.query = ""
        }
        agentSearch.requestBlur()
    }

    /// One bar on every device: a small centred "Agents" title, Back and the Search / New agent
    /// / Prompt history actions. Back sits on the left on iPhone, Mac and a
    /// full-screen iPad; in an iPad window the system window controls take the left corner, so
    /// it joins the right-hand capsule (`SectionBackSlot`). The old "N need you" subtitle is
    /// gone: the rows' amber marks and the minimised rail's counts carry it.
    private var header: some View {
        SectionTopBar(title: "Agents", leading: {
            SectionBackSlot(.leading) { sectionBackButton }
        }) {
            if hSizeClass == .regular {
                hideSidebarButton
                pinSidebarButton
            }
            SectionBackSlot(.trailing) { sectionBackButton }
            if canSearchAgents {
                AgentSearchToggle(search: agentSearch) {
                    toggleAgentSearch()
                }
            }
            if !isDemo {
                SectionBarButton(icon: "plus", label: "New agent") { activeCover = .newAgent }
                promptLogButton(identifier: "prompt-log-button")
            }
        }
    }

    private func promptLogButton(identifier: String) -> some View {
        PromptLogToolbarButton(
            store: promptLog,
            client: client,
            opener: promptLogOpener,
            inSectionBar: true,
            identifier: identifier
        )
    }

    /// One prompt history opener for every clock button: the whole displayed board, archived
    /// agents included, and the live-pane census (herdrup #1012).
    private var promptLogOpener: PromptLogOpener {
        PromptLogOpener(agents: displayedRoster.agents, livePaneIDs: livePaneIDs) { item, target in
            openPromptLogItem(item, target: target)
        }
    }

    /// Opens the prompt's own live pane, resolved by the row the reader tapped
    /// (`PromptLogOpener`); a prompt whose terminal is archived, stopped or gone opens nothing
    /// (its row says so) rather than whatever pane now holds the old pane id.
    private func openPromptLogItem(_ item: PromptLogItem, target: PromptLogTarget) {
        guard let targetPaneID = target.paneID else { return }
        let info = target.agent
        open(PaneSlot(
            paneID: targetPaneID,
            title: info?.displayName ?? item.entry.displayAgentName,
            agent: info,
            initialReply: "",
            siblings: orderedSiblings
        ))
    }

    private var sectionBackButton: some View {
        SectionBarButton(icon: "chevron.left", label: "Back",
                         identifier: "agents-back", action: onDisconnect)
    }

    /// Neutral banner shown at the top of the offline demo workspace with a one-tap exit.
    private var demoBanner: some View {
        HStack(spacing: 12) {
            Text("Demo mode · sample data")
                .font(Typography.app(13, .medium))
                .foregroundStyle(Palette.textDim)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button("Leave demo") { onDisconnect() }
                .font(Typography.app(13, .semibold))
                .foregroundStyle(Palette.brand)
                .buttonStyle(.plain)
                .accessibilityIdentifier("demo-exit-button")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .stroke(Palette.hairline, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("demo-banner")
    }

    /// The top of the roster's scroll content: the collapsible search field (toggled from the
    /// floating top bar) and session pills, which scroll away with the list.
    private func rosterTitleBlock(searchFieldIsOpen: Bool) -> some View {
        let showsSessions = runningSessions.count >= 2
        let showsSearch = searchFieldIsOpen
        return VStack(alignment: .leading, spacing: 6) {
            if isDemo {
                demoBanner
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 6)
            }
            VStack(spacing: 0) {
                if showsSearch {
                    searchField
                        .transition(AppMotion.searchBarTransition(reduceMotion: reduceMotion))
                }
                if showsSessions {
                    SessionPills(
                        sessions: runningSessions,
                        current: session,
                        needsYou: sessionNeedsYou,
                        onSelect: { onSwitchSession($0.default ? nil : $0.name) }
                    )
                    .padding(.top, 4).padding(.bottom, 6)
                    .transition(AppMotion.searchBarTransition(reduceMotion: reduceMotion))
                }
            }
            .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: showsSearch)
            .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: showsSessions)
        }
    }

    /// Agents that need you in each running session, for the pills: this session's count
    /// is the live roster's; the others come from `watchSessions`' periodic peek.
    private var sessionNeedsYou: [String: Int] {
        var counts = otherSessionsNeedYou
        if let here = runningSessions.first(where: { $0.default ? (session ?? "default") == "default" : $0.name == session }) {
            counts[here.name] = fullList.needsYouCount
        }
        return counts
    }

    /// Keeps the session pills current (#347): the machine's running herdr sessions and how
    /// many agents need you in each of the others, every 15 s. A machine whose herdr has no
    /// sessions (or a failed listing) shows no pills. If the session this home is on is no
    /// longer running (stopped since it was remembered), it moves back to the default one.
    /// State is written only when it changed: an equal value still redraws the whole home.
    @MainActor
    private func watchSessions() async {
        while !Task.isCancelled {
            if let listed = try? await client.listSessions() {
                let running = listed.filter(\.running)
                if let session, session != "default", !running.contains(where: { $0.name == session }) {
                    onSwitchSession(nil)
                    return
                }
                if running != runningSessions { runningSessions = running }
                sessionCache?.setRunningSessions(running)
                var counts: [String: Int] = [:]
                if running.count >= 2 {
                    for other in running where (other.default ? "default" : other.name) != (session ?? "default") {
                        let otherSession = other.default ? nil : other.name
                        if let agents = try? await client.agentList(inSession: otherSession) {
                            counts[other.name] = AgentList(agents: agents).needsYouCount
                            sessionCache?.store(agents, session: otherSession)
                        }
                    }
                }
                if counts != otherSessionsNeedYou { otherSessionsNeedYou = counts }
            } else if !runningSessions.isEmpty {
                runningSessions = []
            }
            try? await Task.sleep(nanoseconds: 15_000_000_000)
        }
    }

    /// After a session switch (#386), start from what the app already knows instead of an
    /// empty screen: the running sessions (so the pills don't vanish and reappear), their
    /// needs-you counts, and this session's agents if seen in the last minute. The first
    /// load replaces all of it. Never overwrites a list a load has already published.
    private func seedFromSessionCache() {
        guard let sessionCache else { return }
        if runningSessions.isEmpty, !sessionCache.runningSessions.isEmpty {
            runningSessions = sessionCache.runningSessions
            var counts: [String: Int] = [:]
            for other in runningSessions where (other.default ? "default" : other.name) != (session ?? "default") {
                if let agents = sessionCache.roster(for: other.default ? nil : other.name) {
                    counts[other.name] = AgentList(agents: agents).needsYouCount
                }
            }
            otherSessionsNeedYou = counts
        }
        if agents.isEmpty, let cached = sessionCache.roster(for: session) {
            receiveRoster(agents: cached, accounts: [])
        }
    }

    /// A cold start (slow-network fix 4): the agents this machine's session listed last
    /// time, from disk, while the first load is out. Only onto an empty screen; the first
    /// load replaces it like any reload, rows matched by id, so nothing jumps.
    private func seedFromContentCache() {
        guard agents.isEmpty, let kept = client.contentCache?.agents(), !kept.agents.isEmpty else { return }
        receiveRoster(agents: kept.agents, accounts: [])
        showingCachedRoster = true
    }

    /// The agent search: a collapsible plain text field with Clear once there is text, and Esc
    /// collapsing and clearing it. No mic: the owner found dictating a name to filter the list
    /// useless.
    private var searchField: some View {
        AgentSearchField(search: agentSearch) { text, focus in
            sidebarSearchField(text: text, focus: focus, identifier: "agent-search",
                               outlined: true, onEscape: { closeAgentSearch() })
        }
    }

    /// A sidebar search field: magnifier, text, and Clear once there is text. Shared by the
    /// agents list and Gram's sidebar. Deliberately no mic on either (owner rule): dictating a
    /// filter was useless, and the Gram composer below keeps dictation where it helps.
    /// `outlined` adds the 1 pt hairline the Gram design draws around its field at rest; the
    /// look is `searchFieldChrome`, Esc clears (or runs `onEscape` for a collapsible field).
    private func sidebarSearchField(text: Binding<String>, focus: FocusState<Bool>.Binding,
                                    identifier: String, height: CGFloat = DesignTokens.Size.searchField,
                                    outlined: Bool = false,
                                    onEscape: (() -> Void)? = nil) -> some View {
        HStack(spacing: DesignTokens.Space.stackSmall) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Palette.textDim)
                .accessibilityHidden(true)
            let field = TextField("Search", text: text)
                .font(Typography.app(DesignTokens.Text.Search.size, DesignTokens.Text.Search.weight))
                .foregroundStyle(Palette.text)
                .tint(Palette.brand)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused(focus)
                .accessibilityIdentifier(identifier)
            if let onEscape {
                field.onKeyPress(.escape) {
                    onEscape()
                    return .handled
                }
            } else {
                field.clearsOnEscape(text)
            }
            if !text.wrappedValue.isEmpty {
                Button { text.wrappedValue = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(Palette.textFaint)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: height)
        .frame(maxWidth: .infinity, alignment: .leading)
        .searchFieldChrome(focused: focus.wrappedValue, outlined: outlined)
        .padding(.horizontal, DesignTokens.Space.screenInset).padding(.bottom, 6)
    }

    // MARK: list

    private var agentList: some View {
        agentRosterScroll
    }

    /// macOS runs this iOS target through UIKit's Designed-for-iPad compatibility
    /// runtime. Mutating a lazy stack's sections during momentum scrolling could pin
    /// SwiftUI's main thread, so Mac alone uses an eager stack. Native iPhone/iPad keep
    /// lazy rows so large herds do not build every card and status badge off-screen.
    private var agentRosterScroll: some View {
        agentRosterScrollContent
            .onDisappear { setAgentListScrolling(false) }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { setAgentListScrolling(false) }
            }
    }

    /// Keep the list's scroll position while a compact pane covers it. The home
    /// still consumes every event; only the expensive row construction is deferred.
    /// Always reevaluate on return and on either transition across the background
    /// boundary so the snapshot never lays out a hidden eager stack.
    private struct RosterContent: View, Equatable {
        let covered: Bool
        let mounted: Bool
        let rows: () -> AnyView

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.covered && rhs.covered && lhs.mounted == rhs.mounted
        }

        var body: some View {
            if mounted { rows() }
        }
    }

    private var agentRosterScrollContent: AnyView {
        AnyView(ScrollView {
            RosterContent(covered: hSizeClass != .regular && frontID != nil,
                          mounted: scenePhase.mountsChat) {
                AnyView(VStack(alignment: .leading, spacing: 0) {
                    // Lives outside `AgentRosterSearchBody` so typing never rebuilds the
                    // search TextField or session pills.
                    AgentRosterTitleHeader(search: agentSearch) { fieldOpen in
                        rosterTitleBlock(searchFieldIsOpen: fieldOpen)
                    }
                    AgentRosterSearchBody(search: agentSearch) { activeQuery, results in
                        if activeQuery.isEmpty {
                            agentRosterStack
                        } else {
                            agentSearchResultsList(results: results)
                        }
                    }
                })
            }
                .equatable()
                .coordinateSpace(name: agentRosterContentSpace)
                .background {
                    ScrollActivityObserver(
                        isEnabled: agentRosterIsVisible,
                        onChange: setAgentListScrolling,
                        onSample: { scrollView in
                            needsYouSight.sample(scrollView)
                            rowSwipes.attach(scrollView)
                        }
                    )
                }
        }
        .accessibilityIdentifier("agent-roster-scroll")
        // Keep the complete displayed population available to VoiceOver and UI
        // receipts. Unlike counting row Buttons, this includes collapsed sections.
        .accessibilityValue("\(fullList.rows.count) agents")
        .onAppear {
            agentSearch.updateSource(rows: fullList.rows, stars: Set(groups.document?.stars ?? []))
        }
        .onChange(of: displayedRoster) { _, _ in
            agentSearch.updateSource(rows: fullList.rows, stars: Set(groups.document?.stars ?? []))
            onAgentListDisplayedRosterChange?(rosterScroll.isScrolling)
        }
        .onChange(of: groups.document) { _, doc in
            agentSearch.updateSource(rows: fullList.rows, stars: Set(doc?.stars ?? []))
        }
        .onChange(of: agentRosterIsVisible, initial: true) { _, visible in
            rosterScroll.isVisible = visible
            advanceRosterClock()
        }
        // A covered or hidden roster keeps its rows built; their working rings must not
        // keep turning behind the pane or another tab.
        .environment(\.statusMotion, agentRosterIsVisible && Self.rosterStatusMayMove)
        .contentMargins(.top, agentsHeaderHeight, for: .scrollContent)
        // Pinned under the floating top bar (the sidebar's top on iPad and Mac). An overlay, so it
        // never takes part in the list's layout. Hidden while searching: the filtered list
        // may not show the waiting rows at all.
        .overlay(alignment: .top) {
            AgentSearchNeedsYouPill(
                search: agentSearch,
                sight: needsYouSight,
                waiting: fullList.rows.filter { $0.group == .needsYou },
                onScrollToTop: { needsYouSight.scrollToTop() },
                onOpen: { row in
                    open(PaneSlot(paneID: row.info.paneID, title: row.title, agent: row.info,
                                  initialReply: "", siblings: orderedSiblings))
                }
            )
            .padding(.top, agentsHeaderHeight)
        }
        .overlay(alignment: .top) {
            CachedContentBadge.shown(showingCachedRoster, identifier: "agents-updating")
                .padding(.top, agentsHeaderHeight)
        }
        // The one-time GitHub star bar, floating over the bottom of the roster: just above
        // the tab bar on iPhone, above the sidebar's section bar on iPad. It covers the list
        // rather than moving it; the margin lets the last row scroll clear of it.
        .contentMargins(.bottom, showStarPrompt ? starPromptHeight + Self.starPromptBottomGap + 12 : 0,
                        for: .scrollContent)
        .overlay(alignment: .bottom) {
            if showStarPrompt {
                GitHubStarPromptCard(
                    onStar: {
                        starPromptAnswered = true
                        openURL(GitHubStarPrompt.repositoryURL)
                    },
                    onNotNow: { starPromptAnswered = true })
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { starPromptHeight = $0 }
                    .padding(.horizontal, 16)
                    .padding(.bottom, Self.starPromptBottomGap)
                    .transition(AppMotion.floatingPillTransition(reduceMotion: reduceMotion))
            }
        }
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: showStarPrompt))
    }

    private static let starPromptBottomGap: CGFloat = 12

    /// Whether to show the one-time GitHub star bar: after `GitHubStarPrompt.threshold` owner
    /// prompts, until Star or × answers it. Only the owner's home draws it, so guests never
    /// see it (their home is `GuestHomeView`, and their sends never reach `submitPrompt`).
    private var showStarPrompt: Bool {
        if isDemo { return false }
        // Screenshot mocks and UI tests keep their pixels unless they opt in.
        #if DEBUG
        if ScreenshotMock.mode != nil, !GitHubStarPrompt.mockShowsCard(UITestConfig.environment) {
            return false
        }
        #endif
        return GitHubStarPrompt.isDue(sentPrompts: starPromptSends, answered: starPromptAnswered)
    }

    /// Compact layouts cover the roster when a terminal is fronted. Regular layouts
    /// keep it beside the terminal unless the user minimises the sidebar.
    private var agentRosterIsVisible: Bool {
        guard selectedTab == .agents, scenePhase == .active else { return false }
        if hSizeClass == .regular {
            return sidebarVisible
        }
        return frontID == nil
    }

    /// The roster's "now", behind every row's time-in-state age (`compactTimeInState` in
    /// `card`), the only relative time the list and sidebar draw. In DEBUG a screenshot
    /// mock may pin it with `HERDR_MOCK_NOW` (`MockClock`), so an age reads the same on
    /// every run.
    static func rosterClockNow() -> Date {
        #if DEBUG
        if let pinned = MockClock.pinned { return pinned }
        #endif
        return Date()
    }

    /// Whether the roster's working rings may turn at all. False only in the DEBUG
    /// `desktopref` mock, whose reference screenshots need the ring at rest.
    private static var rosterStatusMayMove: Bool {
        #if DEBUG
        return !DesktopReferenceMock.holdsStill
        #else
        return true
        #endif
    }

    /// Eager on the Mac (see `agentRosterScroll`), and wherever the list shows folders (#552).
    /// With folders, the lazy stack's first vertical scroll never settled: the main thread
    /// spun in SwiftUI's lazy placement (LazySubviewPlacements / LazyStack.place) for good and
    /// the app never went idle (CI runs 40538770025 and 40545816526, sampled). Run 40550430715
    /// narrowed it: the folders list hung lazy with or without swipe actions, and answered in
    /// 4 s eager. The stack's children are whole sections (each an eager VStack of its rows),
    /// so being lazy only ever skipped building an off-screen section; RosterStress scrolls an
    /// 80-agent roster eagerly.
    ///
    /// Rows animate when an agent changes section, joins or leaves
    /// (`AgentRosterSnapshot.groupMembership`, computed once per published roster), not when
    /// a finished turn only reorders a section.
    @ViewBuilder
    private var agentRosterStack: some View {
        let reorderAnimation: Animation? = agentRosterIsVisible && AppMotion.allowed && !reduceMotion
            ? AppMotion.smooth(reduceMotion: false) : nil
        if ProcessInfo.processInfo.isiOSAppOnMac || forceEagerAgentRosterStack || groups.document != nil {
            VStack(alignment: .leading, spacing: 0) {
                agentRosterRows
            }
            .animation(reorderAnimation, value: displayedRoster.groupMembership)
            .onAppear { onEagerAgentRosterStackAppear?() }
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                agentRosterRows
            }
            .animation(reorderAnimation, value: displayedRoster.groupMembership)
        }
    }

    /// Flat, lazily built search results: only visible matching rows are materialized per
    /// keystroke regardless of roster size or folders, keeping row look and actions intact.
    @ViewBuilder
    private func agentSearchResultsList(results: [AgentRosterSearch.Entry]) -> some View {
        if agents.isEmpty {
            emptyLine("no agents")
        } else if results.isEmpty {
            // Agents exist but the search matched none — say so, rather
            // than leave a blank scroll that reads as "no agents".
            emptyLine("no matches")
        } else {
            let siblings = orderedSiblings
            let aboveOpen = itemAboveOpenSearchRow(results)
            let rows = ForEach(results) { entry in
                agentRowButton(entry.row, starred: entry.starred, indented: false,
                               aboveOpen: aboveOpen, siblings: siblings)
            }
            // Eager on the Mac for the same reason as `agentRosterStack`: a lazy stack changed
            // by a live event during a wheel scroll hung the main thread there.
            if ProcessInfo.processInfo.isiOSAppOnMac {
                VStack(alignment: .leading, spacing: 0) { rows }
            } else {
                LazyVStack(alignment: .leading, spacing: 0) { rows }
            }
        }
    }

    @ViewBuilder
    private var agentRosterRows: some View {
        if agents.isEmpty {
            emptyLine("no agents")
        } else {
            let sections = fullList.sections
            if !sections.isEmpty {
                let layout = rosterLayout(sections: sections)
                let aboveOpen = itemAboveOpenRow(layout.sections)
                ForEach(layout.sections, id: \.group) { section in
                    // The needs-you pill (#551) counts every waiting agent, those inside a closed
                    // folder too; the folder row sits in this section, so the section's sight
                    // still says whether anything waiting is on screen.
                    if section.group == .needsYou {
                        sectionView(section, aboveOpen: aboveOpen)
                            .reportsWaitingRowsBottom(to: needsYouSight, active: true)
                    } else {
                        sectionView(section, aboveOpen: aboveOpen)
                    }
                }
                // Folders with none of their agents here, so they can still be renamed or deleted.
                if !layout.emptyFolders.isEmpty {
                    emptyFoldersSection(layout.emptyFolders, aboveOpen: aboveOpen)
                }
            }
        }
        // Archived agents sit below the live herd (above terminals) and only
        // when there are some.
        if !fullList.archived.isEmpty {
            archivedSection
        }
        // Terminals sit BELOW the herd and only when you have some — agents
        // are the priority. Open one from the header's terminal button.
        // Hidden for guests, or when the server does not support `pane.list`.
        if !client.actsAsGuest && sessionTerminals.supported && !sessionTerminals.terminals.isEmpty {
            terminalsSection
        }
    }

    @MainActor
    private func rosterRefreshState() -> AgentRosterRefreshState {
        AgentRosterRefreshState(
            displayed: displayedRoster,
            pending: pendingRoster.snapshot,
            isScrolling: rosterScroll.isScrolling
        )
    }

    @MainActor
    private func armAgentListScrollRecovery() {
        let buffer = rosterScroll
        buffer.recoveryTask?.cancel()
        buffer.recoveryTask = Task { @MainActor [weak buffer] in
            do {
                try await Task.sleep(nanoseconds: 10_000_000_000)
            } catch {
                return
            }
            guard buffer?.isScrolling == true else { return }
            // A missing framework idle transition must degrade to one delayed roster
            // promotion, never permanent suppression of every future refresh.
            setAgentListScrolling(false)
        }
    }

    @MainActor
    private func setAgentListScrolling(_ scrolling: Bool) {
        if scrolling {
            armAgentListScrollRecovery()
        } else {
            rosterScroll.recoveryTask?.cancel()
            rosterScroll.recoveryTask = nil
        }
        let current = rosterRefreshState()
        let next = current.settingScrolling(scrolling)
        guard next != current else { return }
        pendingRoster.snapshot = next.pending
        if next.displayed != displayedRoster { displayedRoster = next.displayed }
        rosterScroll.isScrolling = next.isScrolling
        if !next.isScrolling {
            advanceRosterClock()
            updateLiveAgentBookkeeping()
        }
        onAgentListScrollPhaseChange?(next.isScrolling)
    }

    /// Publish one internally-consistent roster, or coalesce it into the
    /// non-observable scroll-time buffer. Equality gating inside the pure state
    /// transform means an unchanged response performs no SwiftUI state write.
    @MainActor
    private func receiveRoster(agents: [AgentInfo], accounts: [CredentialAccount]) {
        let snapshot = AgentRosterSnapshot(
            agents: agents,
            accounts: accounts,
            livePaneIDs: livePaneIDs
        )
        let current = rosterRefreshState()
        let next = current.receiving(snapshot)
        pendingRoster.snapshot = next.pending
        if next.displayed != displayedRoster { displayedRoster = next.displayed }
        if !rosterScroll.isScrolling {
            advanceRosterClock()
        }
    }

    /// Moves the rows' ages on, only while the list is on screen. The rows read the clock
    /// themselves, so a write redraws them even behind an open pane, past `RosterContent`'s
    /// gate. The list catches up when it comes back into view.
    @MainActor
    private func advanceRosterClock() {
        guard rosterScroll.isVisible else { return }
        rosterClock.advanceIfDue()
    }

    /// The newest roster, including one held in the coalescing window: the base the next
    /// live event patches and the accounts a fresh listing is published with.
    @MainActor
    private func latestRoster() -> AgentRosterCoalescer.Update {
        if let held = rosterPublish.coalescer.pending { return held }
        let latest = rosterRefreshState().latest
        return AgentRosterCoalescer.Update(agents: latest.agents, accounts: latest.accounts)
    }

    /// Hands a roster to `receiveRoster`. `coalesce`: a live event or a background
    /// refresh, published at most once per `AgentRosterCoalescer` window (the first change
    /// after a quiet window at once), so a burst across ~100 agents re-renders the list a
    /// few times a second instead of once per event (the 0x8BADF00D watchdog hang).
    /// Otherwise a person is waiting on it: published now, superseding anything held.
    @MainActor
    private func submitRoster(agents: [AgentInfo], accounts: [CredentialAccount], coalesce: Bool) {
        let update = AgentRosterCoalescer.Update(agents: agents, accounts: accounts)
        let buffer = rosterPublish
        guard coalesce else {
            buffer.flushTask?.cancel()
            buffer.flushTask = nil
            let published = buffer.coalescer.publishImmediately(update, at: .now)
            receiveRoster(agents: published.agents, accounts: published.accounts)
            return
        }
        switch buffer.coalescer.offer(update, at: .now) {
        case .publish(let published):
            receiveRoster(agents: published.agents, accounts: published.accounts)
        case .scheduleFlush(let delay):
            buffer.flushTask?.cancel()
            buffer.flushTask = Task { @MainActor in
                do { try await Task.sleep(for: delay) } catch { return }
                buffer.flushTask = nil
                flushRoster()
            }
        case .coalesced:
            break
        }
    }

    /// Publishes the roster held in the coalescing window, if any.
    @MainActor
    private func flushRoster() {
        let buffer = rosterPublish
        buffer.flushTask?.cancel()
        buffer.flushTask = nil
        guard let held = buffer.coalescer.flush(at: .now) else { return }
        receiveRoster(agents: held.agents, accounts: held.accounts)
        // A held reload may have added or removed panes.
        updateLiveAgentBookkeeping()
    }

    /// Clear a recovered load's error flags without assigning identical `@State`
    /// values on every poll. Those no-op writes still invalidate SwiftUI and can force
    /// the eager Mac roster through layout during a gesture.
    @MainActor
    private func clearSuccessfulLoadState() {
        if error != nil { error = nil }
        if retryFailedAt != nil { retryFailedAt = nil }
        if rejectedFingerprint != nil { rejectedFingerprint = nil }
        if trustFailed { trustFailed = false }
        if herdrMissing { herdrMissing = false }
        if herdrIncompatibleBuild { herdrIncompatibleBuild = false }
        if unavailableDaemonHost != nil { unavailableDaemonHost = nil }
        if loading { loading = false }
    }

    /// Reconcile pane liveness only against the roster that is actually displayed.
    /// A scroll-time fetch stays entirely in the non-observable pending buffer, so a
    /// newly-added or removed pane cannot invalidate the list before idle promotion.
    @MainActor
    private func updateLiveAgentBookkeeping() {
        guard !rosterScroll.isScrolling else { return }
        let live = Set(displayedRoster.agents.map(\.paneID))
        if !live.isSubset(of: everLive) {
            everLive.formUnion(live)
        }
        let retainedSlots = slots.filter {
            $0.paneID == frontID || !everLive.contains($0.paneID) || live.contains($0.paneID)
        }
        if retainedSlots.count != slots.count {
            slots = retainedSlots
        }
        if rosterValidated {
            ChatToolsMemory.store.prune(machine: toolsMachineScope, livePaneIDs: live, keeping: frontID)
            SidePanelMemory.prune(machine: toolsMachineScope, livePaneIDs: live, keeping: frontID)
        }
    }

    private func emptyLine(_ text: String) -> some View {
        Text(text).font(Typography.app(DesignTokens.Text.Empty.size, DesignTokens.Text.Empty.weight))
            .foregroundStyle(Palette.textDim)
            .frame(maxWidth: .infinity).padding(.top, 44)
    }

    // MARK: terminals

    /// The Terminals section: the user's opened shell panes (each reopens its live PTY). Shown
    /// below the agents and only when non-empty, so agents stay the priority. Open a new one
    /// from the header's terminal button; long-press a row to close it.
    private var terminalsSection: AnyView {
        AnyView(VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(AppMotion.smoothMove(reduceMotion: reduceMotion)) {
                    terminalsCollapsed.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    // Count shown when collapsed (so the tally is legible while shut);
                    // expanded, the rows speak for themselves.
                    Text(terminalsCollapsed
                        ? "TERMINALS · \(sessionTerminals.terminals.count)" : "TERMINALS")
                        .font(Typography.microLabel).tracking(DesignTokens.Text.MicroLabel.tracking)
                        .foregroundStyle(Palette.textFaint)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(Palette.textFaint)
                        .rotationEffect(.degrees(terminalsCollapsed ? 0 : 90))
                        .animation(AgentFolderMotion.chevron(reduceMotion: reduceMotion), value: terminalsCollapsed)
                    Rectangle().fill(Palette.hairline).frame(height: DesignTokens.Size.hairline)
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, DesignTokens.Space.screenInset).padding(.top, 10)

            if !terminalsCollapsed {
                ForEach(sessionTerminals.terminals) { terminal in
                    Button {
                        open(PaneSlot(paneID: terminal.paneID, title: terminal.label, agent: nil,
                                      initialReply: "", siblings: []))
                    } label: {
                        terminalCard(terminal)
                    }
                    .buttonStyle(.plain)
                    // Items only write state (see `menuAction`); never rebuilt while open
                    // (StableContextMenu.swift).
                    .stableContextMenu {
                        // Rename = set the pane's daemon `label` (shown in `herdr pane list`) so you
                        // can tell an agent to check this terminal by name.
                        StableMenuItem("Rename", systemImage: "pencil") {
                            renameTarget = .terminal(terminal)
                        }
                        StableMenuItem("Close terminal", systemImage: "xmark.circle", role: .destructive) {
                            menuAction = .closeTerminal(terminal)
                        }
                    }
                }
                .transition(AppMotion.opacityTransition)
            }
        })
    }

    /// The agent a pending "Stop agent" confirmation is about (nil = no dialog). Stop closes the
    /// pane mid-turn, so the context menu stages it here and `agentActions` confirms it.
    @State private var stopCandidate: AgentRow?
    /// The agent a pending "Archive" confirmation is about (nil = no dialog), like Stop.
    @State private var archiveCandidate: AgentRow?

    // MARK: archived

    /// The Archived section (issue #173): agents whose pane was released but whose
    /// session the daemon preserved, so they can be resumed. Collapsed by default and
    /// pinned at the bottom (below agents, above terminals) — an archived agent needs
    /// nothing from you. Structurally mirrors `terminalsSection`. Long-press a row to
    /// Unarchive (resume it into a fresh pane). Archived rows are NOT tappable to a
    /// terminal — there is no live pane to open.
    private var archivedSection: AnyView {
        AnyView(VStack(alignment: .leading, spacing: 0) {
            // #352: a plain list row ("Archived  1 ›") at the end of the roster, not a header.
            disclosureRow("Archived", count: fullList.archived.count, open: !archivedCollapsed) {
                withAnimation(AppMotion.smoothMove(reduceMotion: reduceMotion)) {
                    archivedCollapsed.toggle()
                }
            }

            if !archivedCollapsed {
                ForEach(fullList.archived) { row in
                    archivedCard(row)
                        // Items only write state (see `menuAction`); never rebuilt while open
                        // (StableContextMenu.swift).
                        .stableContextMenu {
                            StableMenuItem("Unarchive", systemImage: "arrow.uturn.up") {
                                menuAction = .unarchive(row)
                            }
                            if forgetSupported {
                                StableMenuItem("Close", systemImage: "xmark", role: .destructive) {
                                    forgetCandidate = row
                                }
                            }
                        }
                }
                .transition(AppMotion.opacityTransition)
            }
        }
        .confirmationDialog(
            forgetCandidate.map { "Close \($0.title)?" } ?? "Close?",
            isPresented: $forgetCandidate.isPresent(),
            titleVisibility: .visible,
            presenting: forgetCandidate
        ) { row in
            Button("Close", role: .destructive) {
                let archived = row.info
                let title = row.title
                Task {
                    await perform(verb: "close", title: title) {
                        try await client.forgetAgent(archived)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Removes from Archived; transcript stays.")
        }
        .coversChat(forgetCandidate != nil))
    }

    /// The unarchive target: an archived agent's pane id is released, so resolve it by
    /// name, falling back to the terminal id, then pane id.
    private func unarchiveTarget(_ info: AgentInfo) -> String {
        info.name ?? info.terminalID ?? info.paneID
    }

    /// A dimmed agent card for the Archived section: same shape as `card`, an archive
    /// glyph instead of the live status badge, and provenance ("archived by X · reason")
    /// as the subtitle.
    private func archivedCard(_ row: AgentRow) -> some View {
        HStack(spacing: DesignTokens.Space.stackLarge) {
            ZStack {
                AgentAvatarView(agent: row.info, name: row.title, size: 40, glyphSize: 17)
                    .opacity(0.5)
                Image(systemName: "archivebox.fill")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title)
                    .font(Typography.app(DesignTokens.Text.CardTitle.size, DesignTokens.Text.CardTitle.weight))
                    .foregroundStyle(Palette.textDim)
                Text(archivedSubtitle(row.info))
                    .font(Typography.machine(DesignTokens.Text.CardSubtitle.size, DesignTokens.Text.CardSubtitle.weight))
                    .foregroundStyle(Palette.textFaint).lineLimit(1)
            }
            Spacer(minLength: DesignTokens.Space.stackMedium)
        }
        .padding(DesignTokens.Space.stackLarge)
        .background(Palette.card)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
            .stroke(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .padding(.horizontal, DesignTokens.Space.screenInset).padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    /// "archived by X · reason" from the `archived` provenance block; degrades to
    /// "archived" when the daemon didn't record a `by`.
    private func archivedSubtitle(_ info: AgentInfo) -> String {
        let by = (info.archived?.by).map { "archived by \($0)" } ?? "archived"
        if let reason = info.archived?.reason, !reason.isEmpty { return "\(by) · \(reason)" }
        return by
    }

    private func terminalCard(_ terminal: SessionTerminal) -> some View {
        HStack(spacing: DesignTokens.Space.stackLarge) {
            ZStack {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.tile).fill(Palette.surfaceRaised)
                    .frame(width: 40, height: 40)
                Image(systemName: "terminal")
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(Palette.textDim)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(terminal.label)
                    .font(Typography.app(DesignTokens.Text.CardTitle.size, DesignTokens.Text.CardTitle.weight))
                    .foregroundStyle(Palette.text)
                Text("shell")
                    .font(Typography.machine(DesignTokens.Text.CardSubtitle.size, DesignTokens.Text.CardSubtitle.weight))
                    .foregroundStyle(Palette.textFaint)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.textFaint)
        }
        .padding(.horizontal, DesignTokens.Space.screenInset).padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    /// Reopen a durable transaction from its recorded target even while the row's
    /// detected agent is nil or already changed. Without a transaction, only exact
    /// native harness kinds participate; guessing would offer a transfer the server
    /// must refuse.
    private func sessionTransferSource(for info: AgentInfo) -> AgentSessionTransferHarness? {
        if let activeTransfer = info.sessionTransfer,
           !activeTransfer.phase.isConclusive {
            return activeTransfer.source
        }
        switch info.agent?.lowercased() {
        case "claude": return .claude
        case "codex": return .codex
        case "omp": return .omp
        default: return nil
        }
    }

    private func sessionTransferTargets(for info: AgentInfo) -> [AgentSessionTransferHarness] {
        if let activeTransfer = info.sessionTransfer,
           !activeTransfer.phase.isConclusive {
            return [activeTransfer.target]
        }
        guard let source = sessionTransferSource(for: info),
              sessionTransferHarnesses.contains(source) else { return [] }
        return [AgentSessionTransferHarness.claude, .codex, .omp].filter {
            $0 != source && sessionTransferHarnesses.contains($0)
        }
    }

    private func isFolded(_ group: AgentGroup) -> Bool {
        collapsed.contains(group) && (idleToggled || !fullList.isOneIdleAgent)
    }

    private func sectionView(_ section: AgentFolderLayout.Section, aboveOpen: String?) -> some View {
        let group = section.group
        let isCollapsed = isFolded(group)
        // Compute the paging list once per section, not inside the per-row button closure
        // (which SwiftUI evaluates eagerly for every row). `orderedSiblings` now filters
        // the cached roster list and performs no sorting.
        let siblings = orderedSiblings
        return VStack(alignment: .leading, spacing: 0) {
            // #352: no section headers. Needs you, working and stopped rows follow each
            // other in that order; a collapsible group (Idle) is one plain row at the end
            // ("Idle  4 ›") that opens its rows underneath. The count includes the agents
            // in its folders.
            if group.startsCollapsed {
                disclosureRow(group.sectionTitle.capitalized, count: section.agentCount,
                              backgroundWorkAgents: backgroundWorkSupported ? section.backgroundWorkAgentCount : 0,
                              open: !isCollapsed,
                              separator: aboveOpen != Self.disclosureKey(group)) {
                    withAnimation(AppMotion.smoothMove(reduceMotion: reduceMotion)) {
                        idleToggled = true
                        if isCollapsed { collapsed.remove(group) } else { collapsed.insert(group) }
                    }
                }
            }

            if !isCollapsed {
                let reveal = AgentFolderMotion.revealPositions(section.items, folderID: folderReveal)
                ForEach(section.items) { item in
                    switch item {
                    case let .agent(row, starred, folderID):
                        agentRowButton(row, starred: starred, indented: folderID != nil,
                                       aboveOpen: aboveOpen, siblings: siblings)
                            .transition(folderID == nil ? .opacity
                                        : AgentFolderMotion.memberTransition(revealPosition: reveal[item.id],
                                                                             reduceMotion: reduceMotion))
                    case let .folder(summary):
                        folderRow(summary, aboveOpen: aboveOpen)
                    }
                }
            }
        }
    }

    /// One agent in the list: tap opens its pane, swipe left stars it or moves it to a
    /// folder (#552), long-press offers every quick action.
    private func agentRowButton(_ row: AgentRow, starred: Bool, indented: Bool,
                                aboveOpen: String?, siblings: [AgentInfo]) -> some View {
        Button {
            open(PaneSlot(paneID: row.info.paneID, title: row.title,
                          agent: row.info, initialReply: "", siblings: siblings))
        } label: {
            card(row, separator: aboveOpen != row.info.paneID, starred: starred, indented: indented)
        }
        .buttonStyle(.plain)
        // Over the sidebar on iPad / Mac, the hovered agent speaks in the empty
        // detail column's glyph field. No state changes here.
        .onContinuousHover(coordinateSpace: .global) { phase in
            switch phase {
            case .active(let location):
                glyphFieldSpotlight.hover(glyphFieldLine(row), globalY: location.y)
            case .ended:
                glyphFieldSpotlight.end(row.id)
            }
        }
        // Bind UI receipts to the tappable row, not a Text child whose
        // `isHittable` is false because the parent Button owns the hit.
        .accessibilityIdentifier("agent-row-\(row.info.paneID)")
        // VoiceOver should expose the same status section that visually
        // classifies this agent. The scroll receipt also uses this value
        // to prove an existing row moved, independently of row count.
        .accessibilityValue(row.group.label)
        // Long-press an agent → quick actions. Items only write state (see
        // `menuAction`); never rebuilt while open (StableContextMenu.swift).
        .stableContextMenu {
            // Rename = set the agent's daemon `name`, which becomes a resolvable
            // mention target (another agent can `herdr agent read <name>`).
            StableMenuItem("Rename", systemImage: "pencil") {
                renameTarget = .agent(row)
            }
            // Avatar… = pick this agent's mascot or photo (herdrup#538). Owner
            // only, on a daemon that stores avatars.
            if avatars.canEdit {
                StableMenuItem("Avatar…", systemImage: "person.crop.circle") {
                    avatarRow = row
                }
            }
            // Star and Move to folder (#552): the swipe's choices, on a server
            // with folders.
            if let name = row.info.name, let document = groups.document {
                StableMenuItem(starred ? "Unstar" : "Star", systemImage: starred ? "star.slash" : "star") {
                    groups.apply(.setStar(name, !starred))
                }
                StableMenuItem(submenu: "Move to folder", systemImage: "folder") {
                    folderMenuItems(for: name, in: document)
                }
            }
            // Restart = close the agent's session and reopen it with
            // --resume in place (keeps the pane). It interrupts a busy
            // agent's turn, so it routes through a confirmation.
            if !isOrdinaryHerdr {
                StableMenuItem("Restart agent", systemImage: "arrow.clockwise") {
                    restartCandidate = row
                }
            }
            // The Topics switch (owner only: guests have no agents list), for omp agents on a
            // daemon with `agent_topics_switch`. It restarts the agent, so it confirms first; a
            // working agent can keep its turn and switch when it goes idle (herdr holds it).
            if topicsSwitchSupported, ChatPreference.isOmp(row.info.agent), let enabled = row.info.topicsEnabled {
                if topicsSwitchWhenIdleSupported, row.info.isTopicsSwitchPending {
                    StableMenuItem(disabled: "Topics switch pending", systemImage: "clock")
                    // HerdrKit checks the server still holds the switch, then sends the agent's
                    // current state, which herdr reads as dropping it.
                    StableMenuItem("Cancel pending switch", systemImage: "xmark.circle") {
                        let request = TopicsSwitchRequest(paneID: row.info.paneID, title: row.title,
                                                          enabled: enabled, cancelsPending: true)
                        Task { await cancelPendingTopicsSwitch(request) }
                    }
                } else {
                    StableMenuItem(enabled ? "Turn off topics" : "Turn on topics", systemImage: "rectangle.stack") {
                        topicsSwitchCandidate = TopicsSwitchRequest(paneID: row.info.paneID, title: row.title,
                                                                    enabled: !enabled,
                                                                    busy: row.info.isWorking || row.info.agentStatus == "blocked")
                    }
                }
            }
            // Harness transfer is deliberately not a restart shortcut. It
            // first builds and verifies a native destination transcript,
            // then opens a review sheet whose explicit confirm performs the
            // cutover. Local-only: the server denies filesystem-authority
            // transfer requests over federation.
            let transferTargets = sessionTransferTargets(for: row.info)
            let hasActiveTransfer = row.info.sessionTransfer
                .map { !$0.phase.isConclusive } ?? false
            if row.info.machineID == nil,
               (sessionTransferSupported || hasActiveTransfer),
               let source = sessionTransferSource(for: row.info),
               !transferTargets.isEmpty {
                StableMenuItem(
                    submenu: transferTargets.count == 1
                        ? "Switch to \(transferTargets[0].displayName)"
                        : "Switch harness",
                    systemImage: "arrow.left.arrow.right"
                ) {
                    for target in transferTargets {
                        StableMenuItem(target.displayName, systemImage: "arrow.right") {
                            transferCandidate = PendingHarnessTransfer(
                                row: row,
                                source: source,
                                target: target
                            )
                        }
                    }
                }
            }
            // Swap = restart the agent onto a DIFFERENT credential account
            // of the same kind (an agent runs only on its own kind's
            // subscriptions). Shown only when the daemon reported at least
            // one same-kind account. The list still INCLUDES the account the
            // agent is already on — swapping to it is a legitimate way to
            // restart — but that one is now marked, because the daemon reports
            // the current account (`account`) and the menu no longer has to
            // guess. Picking an account does NOT fire immediately: it stages a
            // confirmation (swapCandidate), because a swap is a full
            // turn-interrupting restart, and even swapping to the current
            // account restarts (interrupts) the agent rather than being a no-op.
            let swapTargets = accounts.filter { $0.kind == row.info.agent }
            if !swapTargets.isEmpty {
                StableMenuItem(submenu: "Swap subscription", systemImage: "arrow.left.arrow.right") {
                    for acct in swapTargets {
                        StableMenuItem(
                            acct.label
                                + (acct.id == row.info.account ? " (current)" : "")
                                + (acct.active ? "" : " (exhausted)"),
                            systemImage: acct.id == row.info.account
                                ? "person.crop.circle.fill"
                                : "person.crop.circle"
                        ) {
                            swapCandidate = PendingSwap(row: row, account: acct)
                        }
                    }
                }
            }
            // Archive = release the pane but PRESERVE the session so it can be
            // resumed later (`agent.archive`, issue #173). It confirms first
            // (`archiveCandidate`); the daemon REJECTS archiving a mid-turn agent
            // unless forced, so a working agent surfaces that error.
            if !isOrdinaryHerdr {
                StableMenuItem("Archive", systemImage: "archivebox") {
                    archiveCandidate = row
                }
            }
            // Stop = close the pane (`pane.close`, the only stop RPC — its
            // inverse is start), then reload. Destructive, so last, and confirmed
            // (`stopCandidate`).
            StableMenuItem("Stop agent", systemImage: "stop.circle", role: .destructive) {
                stopCandidate = row
            }
        }
        // Swipe left: Star / Unstar and Move to folder, on a server with folders.
        // Outermost, so the row's identifier and value stay on the row itself.
        .trailingSwipeActions(folderSwipeActions(row, starred: starred), id: row.id, in: rowSwipes)
    }

    // MARK: folders and stars (#552)

    /// The list's sections with folders and stars applied. With nothing from the server (an
    /// older server, a guest, or before the first read) it is the plain list.
    private func rosterLayout(sections: [(group: AgentGroup, rows: [AgentRow])]) -> AgentFolderLayout {
        AgentFolderLayout(sections: sections, groups: groups.document, openFolders: groups.openFolders)
    }

    /// A folder: tap opens or closes it in place (kept on this device), long-press renames,
    /// deletes or moves it.
    private func folderRow(_ summary: AgentFolderSummary, aboveOpen: String?) -> some View {
        let folder = summary.folder
        return Button {
            // Saved in this frame; the animation only draws the change.
            let opening = !summary.isOpen
            withAnimation(AgentFolderMotion.toggle(opening: opening, reduceMotion: reduceMotion),
                          completionCriteria: .logicallyComplete) {
                folderReveal = opening && AgentFolderMotion.reveals ? folder.id : nil
                groups.toggleOpen(folder.id)
            } completion: {
                if folderReveal == folder.id { folderReveal = nil }
            }
        } label: {
            AgentFolderRow(summary: summary, sidebar: hSizeClass == .regular,
                           separator: aboveOpen != Self.folderKey(folder.id),
                           showBackgroundWork: backgroundWorkSupported,
                           animateChanges: true,
                           textScale: Typography.scale)
                .equatable()
        }
        .buttonStyle(.listRow)
        .accessibilityIdentifier("agent-folder-\(folder.id)")
        .accessibilityLabel(summary.accessibilityLabel(includeBackgroundWork: backgroundWorkSupported))
        .accessibilityValue("\(summary.isOpen ? "expanded" : "collapsed"), \(summary.waitingCount) waiting, \(summary.stoppedCount) stopped")
        .stableContextMenu {
            if let document = groups.document {
                let ordered = document.orderedFolders
                if guestFolderShareSupported {
                    StableMenuItem("Share folder…", systemImage: "person.badge.plus") {
                        shareFolderCandidate = ShareFolderTarget(
                            folder: folder, agents: folder.guestVisibleAgents(in: summary.members),
                            asleep: folder.asleepCount(in: summary.members))
                    }
                }
                StableMenuItem("Rename", systemImage: "pencil") {
                    folderNameText = folder.name
                    folderNaming = .rename(folder)
                }
                if ordered.first?.id != folder.id {
                    StableMenuItem("Move up", systemImage: "arrow.up") {
                        groups.apply(.moveFolder(folder.id, by: -1))
                    }
                }
                if ordered.last?.id != folder.id {
                    StableMenuItem("Move down", systemImage: "arrow.down") {
                        groups.apply(.moveFolder(folder.id, by: 1))
                    }
                }
                // The agents go back to the list; nothing about them changes.
                StableMenuItem("Delete folder", systemImage: "trash", role: .destructive) {
                    groups.apply(.deleteFolder(folder.id))
                }
            }
        }
    }

    /// Folders none of whose agents are in the list, after the live herd, so they can still be
    /// renamed or deleted.
    private func emptyFoldersSection(_ folders: [AgentFolderSummary], aboveOpen: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(folders, id: \.folder.id) { summary in
                folderRow(summary, aboveOpen: aboveOpen)
            }
        }
    }

    private static func folderKey(_ folderID: String) -> String { "folder:\(folderID)" }

    /// The swipe-left actions of an agent row, from the row outward: Star or Unstar, then Move
    /// to folder. None on a server without folders, and none for an agent with no name to file
    /// it under.
    private func folderSwipeActions(_ row: AgentRow, starred: Bool) -> [RowSwipeAction] {
        guard groups.document != nil, let name = row.info.name else { return [] }
        return [
            RowSwipeAction(title: starred ? "Unstar" : "Star",
                           systemImage: starred ? "star.slash.fill" : "star.fill",
                           tint: Palette.waiting, identifier: "agent-swipe-star") {
                groups.apply(.setStar(name, !starred))
            },
            RowSwipeAction(title: "Move", systemImage: "folder.fill", tint: Palette.brand,
                           ink: Palette.onAccent, identifier: "agent-swipe-move") {
                moveCandidate = row
            },
        ]
    }

    /// The long-press "Move to folder" submenu: every other folder, a new one, and out of the
    /// one it is in.
    @StableMenuBuilder
    private func folderMenuItems(for name: String, in document: AgentGroupsDocument) -> [StableMenuItem] {
        let current = document.folder(containing: name)
        for folder in document.orderedFolders.filter({ $0.id != current?.id }) {
            StableMenuItem(folder.name, systemImage: "folder") {
                groups.apply(.move(name, toFolder: folder.id))
            }
        }
        StableMenuItem("New folder…", systemImage: "folder.badge.plus") {
            beginNewFolder(member: name)
        }
        if let current {
            StableMenuItem("Remove from \(current.name)", systemImage: "folder.badge.minus") {
                groups.apply(.removeFromFolder(name))
            }
        }
    }

    /// The swipe's "Move" choices, as a confirmation dialog.
    @ViewBuilder
    private func moveDialogButtons(_ row: AgentRow) -> some View {
        if let name = row.info.name, let document = groups.document {
            let current = document.folder(containing: name)
            ForEach(document.orderedFolders.filter { $0.id != current?.id }) { folder in
                Button(folder.name) { groups.apply(.move(name, toFolder: folder.id)) }
            }
            Button("New folder…") { beginNewFolder(member: name) }
            if let current {
                Button("Remove from \(current.name)") { groups.apply(.removeFromFolder(name)) }
            }
        }
        Button("Cancel", role: .cancel) {}
    }

    private func beginNewFolder(member: String?) {
        folderNameText = ""
        folderNaming = .new(member: member)
    }

    private func commitFolderName(_ naming: FolderNaming) {
        switch naming {
        case .new(let member):
            groups.createFolder(named: folderNameText, member: member)
        case .rename(let folder):
            if let name = AgentGroupsDocument.folderName(folderNameText) {
                groups.apply(.renameFolder(folder.id, to: name))
            }
        }
    }

    /// A plain roster row that opens or closes a group (#352): label, count and a chevron that
    /// turns down while open, on the ground with an inset divider like the agent rows; held, the
    /// list row's raised pill.
    private func disclosureRow(_ title: String, count: Int, backgroundWorkAgents: Int = 0,
                               open: Bool, separator: Bool = true,
                               _ action: @escaping () -> Void) -> some View {
        let sidebar = hSizeClass == .regular
        // The button reads as one element, so the background-work count is part of its label.
        let label = backgroundWorkAgents > 0
            ? "\(title), \(backgroundWorkAgents) with background work, \(count)"
            : "\(title), \(count)"
        return Button(action: action) {
            HStack(spacing: DesignTokens.Space.stackMedium) {
                Text(title)
                    .font(Typography.app(DesignTokens.Text.DisclosureTitle.size, DesignTokens.Text.DisclosureTitle.weight))
                    .foregroundStyle(Palette.text)
                Spacer(minLength: DesignTokens.Space.stackMedium)
                if backgroundWorkAgents > 0 {
                    BackgroundWorkMark(
                        count: backgroundWorkAgents,
                        sidebar: sidebar,
                        spacing: 5,
                        accessibilityLabel: "\(backgroundWorkAgents) with background work",
                        identifier: "idle-background-work"
                    )
                }
                Text("\(count)")
                    .font(Typography.app(DesignTokens.Text.DisclosureCount.size, DesignTokens.Text.DisclosureCount.weight))
                    .foregroundStyle(Palette.textDim)
                    .monospacedDigit()
                    .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                    .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: count)
                // The folder row's chevron: right when closed, turned 90° while open.
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.textFaint)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .animation(AgentFolderMotion.chevron(reduceMotion: reduceMotion), value: open)
                    .accessibilityHidden(true)
            }
            .padding(.leading, DesignTokens.Space.rowLead).padding(.trailing, DesignTokens.Space.rowTrail)
            .frame(minHeight: DesignTokens.Size.disclosureRow)
            .overlay(alignment: .bottom) {
                if separator {
                    Rectangle().fill(Palette.hairlineQuiet).frame(height: 1 / displayScale)
                        .padding(.leading, DesignTokens.Space.rowLead).padding(.trailing, DesignTokens.Space.rowTrail)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.listRow)
        .accessibilityLabel(label)
        .accessibilityValue(open ? "expanded" : "collapsed")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(open ? "Hides the \(title.lowercased()) agents" : "Shows the \(title.lowercased()) agents")
    }

    /// One agent row (`AgentRosterCard`). Everything the row shows is resolved here into
    /// plain values, so a row whose values did not change skips its body when the list
    /// re-renders for another agent's change.
    private func card(_ row: AgentRow, separator: Bool = true, starred: Bool = false,
                      indented: Bool = false) -> some View {
        let sidebar = hSizeClass == .regular
        let statusSince = row.info.isHibernated
            ? row.info.hibernatedSinceUnixMs ?? row.info.statusSinceUnixMs
            : row.info.statusSinceUnixMs
        return AgentRosterCard(
            row: row,
            separator: separator,
            starred: starred,
            indented: indented,
            sidebar: sidebar,
            isOpen: sidebar && frontID == row.info.paneID,
            showsBackgroundWork: backgroundWorkSupported,
            // `rosterClock` is one shared clock advanced by successful idle polls, rather
            // than a separate TimelineView and timer for every off-screen agent row.
            // A sleeping agent's age counts from when it went to sleep, in the same compact
            // form as every other row ("2d"); its moon icon says what the age is of.
            age: statusSince.flatMap {
                compactTimeInState(
                    sinceUnixMs: $0,
                    nowUnixMs: UInt64(rosterClock.now.timeIntervalSince1970 * 1000)
                )
            },
            account: accountDisplayLabel(accountID: row.info.account, accounts: accounts),
            textScale: Typography.scale
        )
        .equatable()
    }

    // MARK: error / host-key recovery (functional, restyled to the tokens)

    @ViewBuilder
    private func errorView(_ error: String) -> some View {
        Spacer()
        VStack(spacing: 14) {
            // A connect that failed because herdr is not installed gets its OWN
            // recovery screen (heading + install command + instructions link),
            // not the raw stderr — a brand-new user has no way to read the shell
            // diagnostic and know they need to go install the fork.
            if herdrMissing {
                herdrInstallGuidance
            } else if let host = unavailableDaemonHost {
                VStack(spacing: 10) {
                    HStack(spacing: DesignTokens.Space.stackSmall) {
                        StatusDot(.died)
                        Text("herdr isn't running on \(host)")
                            .font(Typography.app(18, .semibold)).foregroundStyle(Palette.text)
                    }
                    Text("herdr is installed, but it isn't running. Start it on that computer, then retry:")
                        .font(Typography.app(13)).foregroundStyle(Palette.textDim)
                        .multilineTextAlignment(.center)
                    CopyableCommand(command: HerdrSetup.startCommand)
                    retryButton
                }
            } else {
                FieldErrorLine(error)
                if let fingerprint = rejectedFingerprint {
                    VStack(spacing: 8) {
                        Text("the host key changed. the server now presents:")
                            .font(Typography.app(12)).foregroundStyle(Palette.textDim)
                        Text(fingerprint).font(Typography.machine(11)).foregroundStyle(Palette.text)
                            .textSelection(.enabled).multilineTextAlignment(.center)
                        Text("trust it ONLY if this exactly matches the key you verified out of band.")
                            .font(Typography.app(12)).foregroundStyle(Palette.textDim).multilineTextAlignment(.center)
                    }
                    Button("trust this key & reconnect") { trustFailed = !onTrustHostKey(fingerprint) }
                        .buttonStyle(.capsule(.secondary))
                    if trustFailed {
                        FieldErrorLine("could not save the verified key to the keychain; not reconnecting. try again.")
                    }
                }
                // Plain retry ONLY for non-host-key errors. After a host-key
                // rejection a bare reconnect could first-contact-trust whatever key
                // next appears (bypassing the fingerprint the user must verify), so
                // the only routes then are "trust this key" above or disconnect.
                if rejectedFingerprint == nil {
                    retryButton
                }
            }
        }
        .padding(24)
        Spacer()
    }

    /// The connect-error screens' retry. A tap dials now rather than after the backoff
    /// earlier failures earned (`HerdrClient.retryNow`), reads "connecting…" while it
    /// tries, and when it fails again says when: before, a tap changed nothing on screen
    /// for up to 30 s and then showed the same words, so it looked like it did nothing.
    @ViewBuilder private var retryButton: some View {
        Button(retrying ? "connecting…" : "retry") { Task { await retryConnect() } }
            .buttonStyle(.capsule(.secondary))
            .disabled(retrying)
        if let retryFailedAt, !retrying {
            Text("tried again at \(retryFailedAt.formatted(date: .omitted, time: .standard))")
                .font(Typography.app(12)).foregroundStyle(Palette.textDim)
        }
    }

    @MainActor
    private func retryConnect() async {
        guard !retrying else { return }
        retrying = true
        await client.retryNow()
        await load(retry: true)
        retrying = false
    }

    /// The install one-liner, kept where BOTH screens that show it can reach it.
    ///
    /// It used to be `private static` on this view alone, which is why the first-run
    /// screen could not show it: the only place explaining how to install herdr was
    /// `herdrInstallGuidance`, reachable only AFTER a successful SSH login — visible
    /// solely to people who had already solved the problem it explains.
    private static var herdrInstallCommand: String { HerdrSetup.installCommand }

    /// Shown in place of the raw stderr when the connect failed because herdr is not
    /// installed (`herdrMissing`). Reuses the
    /// Gram setup card's command-box + Copy idiom, plus the shared install link.
    @ViewBuilder private var herdrInstallGuidance: some View {
        Image(systemName: "arrow.triangle.branch")
            .font(.system(size: 34, weight: .regular))
            .foregroundStyle(Palette.waiting)
        VStack(spacing: 8) {
            Text(herdrIncompatibleBuild ? "herdr here needs an update" : "herdr isn't installed here")
                .font(Typography.app(20, .bold)).foregroundStyle(Palette.text)
                .multilineTextAlignment(.center)
            Text(herdrIncompatibleBuild
                 ? "The herdr on this computer can't talk to the app yet. Update it, then reconnect."
                 : "The app needs herdr on this computer to show your agents. Install it, then reconnect.")
                .font(Typography.app(14)).foregroundStyle(Palette.textDim)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        // Copy box: run this on the machine, then reconnect.
        VStack(alignment: .leading, spacing: 10) {
            Text("Run this on your machine, then reconnect:")
                .font(Typography.app(13)).foregroundStyle(Palette.textDim)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(Self.herdrInstallCommand)
                .font(Typography.machine(11)).foregroundStyle(Palette.textDim)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Palette.groundMachine))
            Button {
                UIPasteboard.general.string = Self.herdrInstallCommand
                installCmdCopied = true
            } label: {
                Text(installCmdCopied ? "Copied ✓" : "Copy command")
            }
            .buttonStyle(.capsule(.filled, fullWidth: true))
        }
        .padding(.top, 4)
        // Full instructions (every install variant) + retry once it's installed.
        InstallInstructionsLink(label: "Full install instructions")
        retryButton
            .padding(.top, 2)
    }

    /// `retry`: a person's tap started this load, so its failure, if it is the one shown,
    /// is stamped with when it happened (`retryFailedAt`).
    @MainActor
    /// `coalesce`: a background refresh (the poll, an event-driven reload) that publishes
    /// through the coalescing window; every other load is one a person waits on.
    private func load(retry: Bool = false, coalesce: Bool = false) async {
        // Main-actor isolation prevents simultaneous mutation, not out-of-order
        // completion across awaits. Only the most recently STARTED load may publish.
        let loadToken = rosterLoadGate.begin()
        // Live updates received from here on may postdate this load's snapshot; they
        // are replayed onto it below so a slower reload cannot undo them.
        let liveMark = liveEvents.ledger.mark
        let startedAt = ContinuousClock.now
        // Spinner ONLY when there is nothing to show yet (genuine first load, or after a
        // reconnect cleared `agents` via `.id(session)`). A re-entry with a populated list
        // refreshes silently — stale-while-revalidate — instead of blanking to a spinner.
        if agents.isEmpty, !loading { loading = true }
        defer {
            if rosterLoadGate.accepts(loadToken), loading { loading = false }
        }
        // accounts.list and the once-per-home ping leave WITH agent.list, not after it:
        // one round trip for the three instead of three in a row (~1 s on 3G). Their
        // answers are still applied after the list's, as before. Unstructured, so a
        // failed list returns at once instead of waiting for them.
        let client = client
        sessionTerminals.attach(hostKey: hostKey, isDefaultSession: session == nil)
        let accountsFetch = Task { try? await client.accountsList() }
        if !client.actsAsGuest {
            Task { await sessionTerminals.refresh(client: client) }
        }
        let capabilitiesFetch: Task<Result<ServerCapabilities?, Error>, Never>? =
            checkedSessionTransferCapability ? nil : Task {
                do { return .success(try await client.serverCapabilities()) } catch { return .failure(error) }
            }
        // The first load of this home takes the connect pre-warm's `agent.list` (in
        // flight, or answered within the 10 s reveal cap) instead of fetching it again:
        // no status stream is open yet and no live update recorded, so there is nothing
        // that list could predate. Every later load asks for a list sent after it
        // started: polls want fresh data, the stream's start and its lifecycle events
        // reload to learn what changed since, and the ledger replays from this start.
        let firstLoad = !liveEvents.loadStarted
        liveEvents.loadStarted = true
        let sentAfter = firstLoad ? startedAt - .seconds(10) : startedAt
        do {
            let listing = try await client.agentListing(sentAfter: sentAfter)
            guard rosterLoadGate.accepts(loadToken) else { return }
            if let origin = listing.originCapabilities {
                setLiveEventsSupported(origin.eventsV2)
                if origin.agentBackgroundWork != backgroundWorkSupported {
                    backgroundWorkSupported = origin.agentBackgroundWork
                }
                if origin.paneHibernation != hibernationSupported {
                    hibernationSupported = origin.paneHibernation
                }
                if origin.guestFolderShare != guestFolderShareSupported {
                    guestFolderShareSupported = origin.guestFolderShare
                }
            }
            liveEvents.backstop.loadSucceeded(startedAt: startedAt)
            liveEvents.unlistedReloads.loadPublished(startedAt: startedAt)
            liveEvents.ledger.settle(through: liveMark)
            let fetched = liveEvents.ledger.replay(onto: listing.agents, after: liveMark)

            // Agent state is the latency-sensitive payload. Publish it immediately
            // with the freshest account roster already in memory; never make visible
            // statuses wait behind the best-effort accounts.list request. A later
            // account response causes a second publication only when account data
            // actually changed, because receiveRoster is equality-gated.
            let latestAccounts = latestRoster().accounts
            submitRoster(agents: fetched, accounts: latestAccounts, coalesce: coalesce)
            sessionTerminals.updateAgentOwners(fetched)
            sessionCache?.store(fetched, session: session)
            if showingCachedRoster { showingCachedRoster = false }   // fresh rows replaced the kept ones
            if !rosterValidated { rosterValidated = true }
            // Retry an inconclusive probe after the next successful list, including
            // recovery on this same screen. Never delay publishing the roster.
            if !isDemo, !identifiedFork, !probingFork {
                probingFork = true
                Task {
                    defer { probingFork = false }
                    let probe = await client.probeFork()
                    guard probe != .indeterminate else { return }
                    identifiedFork = true
                    let ordinary = probe == .notFork
                    isOrdinaryHerdr = ordinary
                    serverUpdate?.ordinaryHerdr = ordinary
                    if ordinary && selectedTab == .gram { selectedTab = .agents }
                    UsagePingLaunch.firstStep(.connected(ordinary ? .ordinary : .ours))
                }
            }

            clearSuccessfulLoadState()
            // Prune keep-mounted panes whose agent is gone (Stopped / vanished) so no dead
            // terminal lingers warm — but only a slot that was ONCE seen live and has now
            // vanished (never a still-booting spawn pane, which is absent by design while its
            // composer comes up — pruning it would cancel its one-shot prefill delivery). Never
            // prune the FRONT pane, so the reader isn't yanked off an exited terminal.
            updateLiveAgentBookkeeping()
            applyDeepLink(afterLoad: true)   // agents + roster loaded — front any pending push target
            openGramIfPending()              // a cold-launch gram tap opens the Gram page once loaded

            // Refresh account labels independently. A transient failure, or an older
            // daemon without accounts.list, keeps the freshest successful value. The
            // post-await generation check prevents a stalled older load from replacing
            // either the visible or pending snapshot after a newer load completes.
            if let fetchedAccounts = await accountsFetch.value {
                guard rosterLoadGate.accepts(loadToken) else { return }
                // Replayed again: live updates may have landed during this await.
                submitRoster(agents: liveEvents.ledger.replay(onto: listing.agents, after: liveMark),
                             accounts: fetchedAccounts, coalesce: coalesce)
            } else {
                guard rosterLoadGate.accepts(loadToken) else { return }
            }

            // Ping once per connected HomeView to feature-detect the transactional
            // transfer API, and `events_v2` on a daemon whose agent.list predates
            // `origin_capabilities`. Missing capabilities on an older daemon are a
            // successful negative result; a transport error is retried on the next load.
            if let capabilitiesFetch, !checkedSessionTransferCapability {
                do {
                    let capabilities = try await capabilitiesFetch.value.get()
                    guard rosterLoadGate.accepts(loadToken) else { return }
                    if listing.originCapabilities == nil {
                        setLiveEventsSupported(capabilities?.eventsV2 == true)
                        let bgSupported = capabilities?.agentBackgroundWork == true
                        if bgSupported != backgroundWorkSupported {
                            backgroundWorkSupported = bgSupported
                        }
                        let hibSupported = capabilities?.paneHibernation == true
                        if hibSupported != hibernationSupported {
                            hibernationSupported = hibSupported
                        }
                    }
                    sessionTransferSupported = capabilities?.agentSessionTransfer == true
                    forgetSupported = capabilities?.agentForget == true
                    topicsSwitchSupported = capabilities?.agentTopicsSwitch == true
                    topicsSwitchWhenIdleSupported = capabilities?.agentTopicsSwitchWhenIdle == true
                    avatars.canEdit = capabilities?.agentAvatar == true
                    groups.setSupported(capabilities?.agentGroups == true)
                    guestFolderShareSupported = capabilities?.guestFolderShare == true
                    // PARSED HERE, IN THE SAME BLOCK THAT MARKS THE CHECK DONE.
                    //
                    // My first conflict resolution kept BOTH this gated probe and the
                    // one main added, so a transient failure of the first left
                    // `sessionTransferHarnesses` empty while the second set
                    // `checkedSessionTransferCapability` and suppressed any retry — an
                    // OMP-capable daemon would then offer NO transfer target for the
                    // lifetime of this HomeView. Consolidated to one probe, and
                    // populating the set and setting the flag are now inseparable.
                    if sessionTransferSupported {
                        if let advertised = capabilities?.agentSessionTransferHarnesses {
                            sessionTransferHarnesses = Set(advertised.filter { harness in
                                switch harness {
                                case .claude, .codex, .omp:
                                    return true
                                case .unrecognised:
                                    return false
                                }
                            })
                        } else {
                            // Older transfer-capable daemons predate the explicit list
                            // and support exactly Claude Code and Codex.
                            sessionTransferHarnesses = [.claude, .codex]
                        }
                    } else {
                        sessionTransferHarnesses = []
                    }
                    checkedSessionTransferCapability = true
                } catch {
                    guard rosterLoadGate.accepts(loadToken) else { return }
                    // Keep the control hidden and retry on a later refresh. Existing
                    // transfer state still makes the menu visible so a Ready/rollback
                    // transaction can always be reopened.
                }
            }
            // Folders and stars: the first load after the ping reads the document, later
            // loads re-read it at most once a minute. Off the roster's path, so a slow
            // answer never holds the list back.
            Task { await groups.refresh() }
        } catch {
            // A stale failure must not replace a newer success, clear its deep link,
            // or turn a recovered connection back into an error screen.
            guard rosterLoadGate.accepts(loadToken) else { return }
            if !isDemo, !rosterValidated, !(error is CancellationError) {
                UsagePingLaunch.firstStep(.connectFailed(FirstSteps.FailureReason(error: error)))
            }
            liveEvents.backstop.loadFailed()
            let rejected: String?
            var notInstalled = false
            var incompatibleBuild = false
            var daemonHost: String?
            if let transportError = error as? TransportError {
                if case .hostKeyRejected(_, let fingerprint) = transportError {
                    rejected = fingerprint
                } else {
                    rejected = nil
                    if case .herdrNotInstalled = transportError { notInstalled = true }
                    // herdr is present but can't run the app bridge (too old / not the
                    // fork). Same recovery screen — the remedy is install/update the fork
                    // — with a heading that fits (see `herdrInstallGuidance`).
                    if case .herdrIncompatible = transportError {
                        notInstalled = true
                        incompatibleBuild = true
                    }
                    if case .daemonUnavailable(let host) = transportError {
                        daemonHost = host
                    }
                }
            } else {
                rejected = nil
            }
            // A BACKGROUND refresh failure keeps the stale-but-good list rather than blowing it
            // away into the error screen. Surface the error only when there is nothing to show —
            // EXCEPT a host-key rejection, which always surfaces (a mid-session key change must
            // never be hidden behind a cached list), and any failure before the first success
            // on this connection (`rosterValidated`): the rows are last launch's (or another
            // session's), so this is the connect failing (auth, no herdr, daemon down), not a
            // refresh, and its guidance must show, the newest failure's on every Retry.
            if agents.isEmpty || rejected != nil || !rosterValidated {
                let message = "\(error)"
                if retry {
                    retryFailedAt = Date()
                } else if message != self.error {
                    retryFailedAt = nil   // another failure: the retry's time is not its
                }
                self.error = message
                rejectedFingerprint = rejected
                // Only when this is the surfaced error do we drive the install-guidance
                // branch; a no-herdr connect always has an empty list, so it surfaces here.
                herdrMissing = notInstalled
                herdrIncompatibleBuild = incompatibleBuild
                unavailableDaemonHost = daemonHost
            }
            // The error replaces the "Updating…" mark, which would otherwise stay for good.
            if showingCachedRoster { showingCachedRoster = false }
            // DROP a pending deep-link this failed load couldn't service, rather than leave it armed:
            // a push targets a just-now event, so firing it after some much-later successful load would
            // yank the reader into a stale pane (an agent that may have finished long ago). If it was
            // already opened by the onChange path, this is nil already. They can reopen from the list.
            push.pendingPaneID = nil
            // Same for a pending gram tap: a message does not go stale like a pane,
            // but popping the Gram cover on some much-later successful load is a
            // surprise; drop it for the same reason and consistency.
            push.pendingGram = false
        }
    }

    // MARK: Live status stream

    /// Records the daemon's `events_v2` advertisement. Writes the observable flag
    /// only on a change, and never re-enables a request the daemon already refused.
    @MainActor
    private func setLiveEventsSupported(_ advertised: Bool) {
        let supported = advertised && !liveEvents.refused
        if supported != liveEventsSupported { liveEventsSupported = supported }
    }

    /// Holds the all-panes status subscription until the task is cancelled
    /// (background, capability loss, or the view going away), reconnecting with
    /// backoff whenever the stream ends: the SSH channel dropped, the daemon
    /// restarted, or the silence watchdog gave up on a half-open connection.
    @MainActor
    private func runLiveEvents() async {
        var backoff = ReconnectBackoff()
        defer { liveEvents.streaming = false }
        while !Task.isCancelled {
            var acknowledged = false
            do {
                for try await line in client.subscribeAgentStatus(
                    includeBackgroundWork: backgroundWorkSupported,
                    includeHibernation: hibernationSupported
                ) {
                    if case .started = line {
                        acknowledged = true
                        liveEvents.streaming = true
                        // Anything that changed while no stream was open (first
                        // connect, or the gap before this reconnect) is only in
                        // agent.list.
                        requestRosterReload()
                    } else {
                        // Only a stream that delivers something counts as healthy,
                        // so a daemon that acknowledges and hangs up at once still
                        // backs off instead of reconnecting every second.
                        backoff.reset()
                        receiveLiveEvent(line)
                    }
                }
            } catch is APIError where !acknowledged {
                // The daemon refused the request itself (it advertised events_v2 but
                // rejects entries without pane_id). Retrying cannot help; the 5 s
                // poll carries on for this connection.
                liveEvents.streaming = false
                liveEvents.refused = true
                liveEventsSupported = false
                return
            } catch {
                // A dropped or silent stream: reconnect below.
            }
            liveEvents.streaming = false
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: backoff.next())
        }
    }

    /// Patches the listed row a status or turn event names; lifecycle events,
    /// `lagged`, and status or turn events for an agent pane the list does not show
    /// yet reload agent.list (coalesced by `requestRosterReload`, and once per
    /// unlisted pane until a later load publishes).
    @MainActor
    private func receiveLiveEvent(_ line: AgentStatusStreamLine) {
        wakeStore.receive(line)
        let now = Date()
        if let update = line.liveUpdate {
            liveEvents.ledger.record(update, receivedAt: now)
        }
        let latest = latestRoster()
        let effect = latest.agents.effect(of: line, receivedAt: now)
        // The list changed after any `agent.list` already sent: a page opened from the
        // patched row must not re-resolve to the client's older cached list.
        if line.liveUpdate != nil || effect != .ignore { client.noteAgentListChanged() }
        switch effect {
        case .patch(let patched):
            submitRoster(agents: patched, accounts: latest.accounts, coalesce: true)
        case .patchAndReload(let patched):
            // A pending Topics switch: herdr may have applied it, which only agent.list shows.
            submitRoster(agents: patched, accounts: latest.accounts, coalesce: true)
            requestRosterReload()
        case .reload:
            requestRosterReload()
        case .reloadForUnlistedPane(let pane):
            if liveEvents.unlistedReloads.request(pane, at: .now) { requestRosterReload() }
        case .ignore:
            break
        }
    }

    /// Coalesces event-driven reloads: a burst of pane lifecycle events costs one
    /// load in flight plus at most one queued behind it.
    @MainActor
    private func requestRosterReload() {
        guard liveEvents.reloadTask == nil else {
            liveEvents.reloadAgain = true
            return
        }
        let buffer = liveEvents
        buffer.reloadTask = Task { @MainActor in
            repeat {
                buffer.reloadAgain = false
                await load(coalesce: true)
            } while buffer.reloadAgain && !Task.isCancelled
            buffer.reloadTask = nil
        }
    }
}

/// Shared status-age clock for agent rows, owned outside `TerminalHomeView`'s `@State`.
/// Advancing it on a backstop poll or scroll-end invalidates only the roster body that
/// formats row ages — never `TerminalHomeView.body`, `TabView`, `PaneKeepAliveContainer`,
/// `GramView`, `SettingsView`, or `SectionTopBar`.
@MainActor @Observable
private final class RosterClock {
    var now = TerminalHomeView.rosterClockNow()

    func advanceIfDue() {
        let current = TerminalHomeView.rosterClockNow()
        if current.timeIntervalSince(now) >= 5 {
            now = current
        }
    }
}

/// Owns the Agents list's search text, open flag, and memoised search results outside
/// `TerminalHomeView`'s `@State`. Only the narrow subviews that read each property
/// re-evaluate when typing: `TerminalHomeView.body`, `TabView`, `PaneKeepAliveContainer`,
/// `GramView`, `SettingsView`, `SectionTopBar`, and `AgentRosterTitleHeader` (the search
/// field itself) stay untouched on every keystroke.
@MainActor @Observable
private final class AgentSearchModel {
    static let debounceNanoseconds: UInt64 = 100_000_000

    /// Immediate text bound to the TextField; never debounced so typing stays responsive.
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            syncFlags()
            scheduleResultsUpdate(wasEmpty: oldValue.isEmpty)
        }
    }
    var isOpen = false {
        didSet { syncFlags() }
    }
    /// True while the search field is shown (`isOpen || !query.isEmpty`); flips only on
    /// open/close, never per typed character.
    private(set) var isFieldOpen = false
    /// True while `query` is non-empty; flips only on empty ↔ non-empty.
    private(set) var hasQuery = false
    /// The query currently reflected in `results` (immediate on empty ↔ non-empty,
    /// debounced ~100 ms while refining a non-empty query).
    private(set) var activeQuery = ""
    /// Memoised matching rows for `activeQuery`, computed once per query/source change
    /// outside SwiftUI `body`.
    private(set) var results: [AgentRosterSearch.Entry] = []
    /// Monotonic focus/blur requests for `AgentSearchField`, keeping `@FocusState` off
    /// `TerminalHomeView`.
    private(set) var focusRequest = 0
    private(set) var blurRequest = 0

    @ObservationIgnored private var pendingFocus = false
    @ObservationIgnored private var sourceRows: [AgentRow] = []
    @ObservationIgnored private var sourceStars: Set<String> = []
    @ObservationIgnored private var memo = AgentRosterSearchMemo()
    @ObservationIgnored private var debounceTask: Task<Void, Never>?

    func requestFocus() {
        pendingFocus = true
        focusRequest &+= 1
    }

    func requestBlur() {
        pendingFocus = false
        blurRequest &+= 1
    }

    func consumePendingFocus() -> Bool {
        guard pendingFocus else { return false }
        pendingFocus = false
        return true
    }

    /// Keeps the roster rows and stars current. Re-filters immediately only when a search
    /// is active; otherwise O(1) reference update with zero filtering work.
    func updateSource(rows: [AgentRow], stars: Set<String>) {
        sourceRows = rows
        sourceStars = stars
        guard !activeQuery.isEmpty else { return }
        applyQuery(activeQuery)
    }

    private func syncFlags() {
        let fieldOpen = isOpen || !query.isEmpty
        if fieldOpen != isFieldOpen { isFieldOpen = fieldOpen }
        let nonEmpty = !query.isEmpty
        if nonEmpty != hasQuery { hasQuery = nonEmpty }
    }

    private func scheduleResultsUpdate(wasEmpty: Bool) {
        debounceTask?.cancel()
        debounceTask = nil
        let target = query
        if target.isEmpty {
            memo.clear()
            if !results.isEmpty { results = [] }
            if !activeQuery.isEmpty { activeQuery = "" }
            return
        }
        // Apply immediately on empty -> non-empty so the first typed character switches to
        // the lazy search list without debounce lag; debounce subsequent keystrokes (~100 ms).
        if wasEmpty {
            applyQuery(target)
            return
        }
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.debounceNanoseconds)
            guard let self, !Task.isCancelled, self.query == target else { return }
            self.applyQuery(target)
        }
    }

    private func applyQuery(_ target: String) {
        let didFilter = memo.update(rows: sourceRows, stars: sourceStars, query: target)
        #if DEBUG
        if didFilter { RosterRenderCounts.recordFilter() }
        #endif
        if results != memo.results { results = memo.results }
        if activeQuery != target { activeQuery = target }
    }
}

/// Owns `@FocusState` for the collapsible Agents search field so focusing, typing,
/// clearing, or blurring the field never invalidates `TerminalHomeView.body`.
private struct AgentSearchField<Content: View>: View {
    let search: AgentSearchModel
    @ViewBuilder let content: (Binding<String>, FocusState<Bool>.Binding) -> Content
    @FocusState private var focused: Bool

    var body: some View {
        let binding = Binding(get: { search.query }, set: { search.query = $0 })
        content(binding, $focused)
            .onAppear {
                if search.consumePendingFocus() { focused = true }
            }
            .onChange(of: search.focusRequest) { _, _ in
                _ = search.consumePendingFocus()
                focused = true
            }
            .onChange(of: search.blurRequest) { _, _ in
                _ = search.consumePendingFocus()
                focused = false
            }
    }
}

/// Header search toggle scoped to `AgentSearchModel.isFieldOpen` so typing never
/// invalidates `SectionTopBar` or `TerminalHomeView`.
private struct AgentSearchToggle: View {
    let search: AgentSearchModel
    let action: () -> Void

    var body: some View {
        InlineSearchToggle(isOpen: search.isFieldOpen,
                           identifier: "agent-search-toggle",
                           inSectionBar: true,
                           action: action)
    }
}

/// Needs-you pill scoped to `AgentSearchModel.hasQuery` so typing never invalidates
/// `TerminalHomeView` or re-runs the pill on subsequent characters.
private struct AgentSearchNeedsYouPill: View {
    let search: AgentSearchModel
    let sight: NeedsYouSight
    let waiting: [AgentRow]
    let onScrollToTop: () -> Void
    let onOpen: (AgentRow) -> Void

    var body: some View {
        NeedsYouPill(sight: sight,
                     waiting: search.hasQuery ? [] : waiting,
                     onScrollToTop: onScrollToTop,
                     onOpen: onOpen)
    }
}

/// Scopes `@Observable` tracking of `AgentSearchModel.isFieldOpen` to the search header
/// above the roster results so typing never rebuilds the search `TextField` or session pills.
private struct AgentRosterTitleHeader<Content: View>: View {
    let search: AgentSearchModel
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(search.isFieldOpen)
    }
}

/// Scopes `@Observable` tracking of `AgentSearchModel.activeQuery` and `.results` to the
/// roster body inside the scroll view, keeping `TerminalHomeView.body` and the search field
/// out of the per-keystroke dependency graph.
private struct AgentRosterSearchBody<Content: View>: View {
    let search: AgentSearchModel
    @ViewBuilder let content: (String, [AgentRosterSearch.Entry]) -> Content

    var body: some View {
        content(search.activeQuery, search.results)
    }
}

/// #352: a Messages-style row. Full width on the ground (no card), a 52 pt round avatar
/// with the status as a small badge on it, the name over a two-line preview, and an inset
/// divider. A waiting agent is marked by its "!" badge and a bright preview only; the old
/// amber dot left of the avatar duplicated the badge and was removed at the owner's request.
/// Every marker the card had stays: account, time in state, no account, stale, offline.
/// `starred` draws the star after the name (#552); `indented` is an agent shown under its
/// open folder.
///
/// Its inputs are plain values (the home resolves the open row, the time in state and the
/// account label), so it is `.equatable()`: a roster publication redraws only the rows it
/// changed, not all of them (the 105-agent watchdog hang).
private struct AgentRosterCard: View, Equatable {
    let row: AgentRow
    let separator: Bool
    let starred: Bool
    let indented: Bool
    /// Regular width: the sidebar's row metrics.
    let sidebar: Bool
    /// The selected sidebar row retains its rounded highlight.
    let isOpen: Bool
    let showsBackgroundWork: Bool
    /// How long the agent has been in its current state ("5m/2h/3d"), derived from the
    /// daemon's status_since (#173). Absent on an older server / before the first
    /// transition — then nothing, never a wrong value.
    let age: String?
    /// Which account this agent is actually on. Shown only when the daemon reports one, so
    /// an older server or a default-account agent renders exactly as before rather than
    /// gaining an empty line.
    let account: String?
    /// The app's text-size setting (`Typography.scale`), an input so a change redraws.
    let textScale: CGFloat
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: AgentRosterCard, rhs: AgentRosterCard) -> Bool {
        MainActor.assumeIsolated {
            lhs.row == rhs.row
                && lhs.separator == rhs.separator
                && lhs.starred == rhs.starred
                && lhs.indented == rhs.indented
                && lhs.sidebar == rhs.sidebar
                && lhs.isOpen == rhs.isOpen
                && lhs.showsBackgroundWork == rhs.showsBackgroundWork
                && lhs.age == rhs.age
                && lhs.account == rhs.account
                && lhs.textScale == rhs.textScale
        }
    }

    var body: some View {
        let _ = HangWatch.trace("row", id: "")
        #if DEBUG
        let _ = RosterRenderCounts.recordRow()
        #endif
        // Fixed two-line rows; scale the text area with the app's text-size setting.
        let avatar = sidebar ? DesignTokens.Size.avatarSidebar : DesignTokens.Size.avatarPhone
        let nameSize = sidebar ? DesignTokens.Text.RowName.size : DesignTokens.Text.RowNamePhone.size
        let nameWeight = sidebar ? DesignTokens.Text.RowName.weight : DesignTokens.Text.RowNamePhone.weight
        HStack(alignment: .center, spacing: 0) {
            // The row's leading inset (where the needs-you dot used to sit).
            // An agent inside an open folder sits one step in, under the folder's picture.
            Color.clear.frame(width: indented ? DesignTokens.Space.rowLeadIndented : DesignTokens.Space.rowLead,
                              height: 1)
            AgentAvatar(name: row.title,
                        badge: row.info.isUnreachable ? .offline : AgentAvatarBadge(row.group),
                        badgeLabel: row.info.isUnreachable ? "offline" : row.group.label,
                        diameter: avatar,
                        glyphSize: sidebar ? DesignTokens.Size.avatarGlyphSidebar : DesignTokens.Size.avatarGlyphPhone,
                        info: row.info)
            .padding(.trailing, DesignTokens.Space.avatarGap)
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    Text(row.title).font(.system(size: nameSize * textScale, weight: nameWeight)).foregroundStyle(Palette.text)
                        .lineLimit(1)
                    if starred {
                        Image(systemName: "star.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Palette.waiting)
                            .accessibilityLabel("starred")
                    }
                    markers
                    if showsBackgroundWork, row.group != .working, row.info.backgroundWorkTotal > 0 {
                        BackgroundWorkMark(
                            count: row.info.backgroundWorkTotal,
                            sidebar: sidebar,
                            spacing: 4,
                            accessibilityLabel: "\(row.info.backgroundWorkTotal) running in background",
                            identifier: "agent-row-background-\(row.info.paneID)"
                        )
                    }
                    Spacer(minLength: DesignTokens.Space.stackSmall)
                    if let age {
                        Text(age)
                            .font(Typography.app(sidebar ? DesignTokens.Text.RowAge.size : DesignTokens.Text.RowAgePhone.size))
                            .foregroundStyle(Palette.textDim)
                            .monospacedDigit()
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.textFaint)
                        .accessibilityHidden(true)
                }
                // The preview: what it is doing (folder · activity). A waiting agent's reads in
                // the primary colour, like an unread message.
                Text(Self.subtitle(row.info))
                    .font(.system(size: (sidebar ? DesignTokens.Text.RowPreview.size
                                                 : DesignTokens.Text.RowPreviewPhone.size) * textScale))
                    .foregroundStyle(row.group == .needsYou ? Palette.text : Palette.textDim)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if let account {
                    Text(account)
                        .font(Typography.machine(DesignTokens.Text.AccountLabel.size))
                        .foregroundStyle(row.info.hasUnresolvedAccount ? Palette.textDim : Palette.textFaint)
                        .lineLimit(1)
                }
            }
            .padding(.trailing, DesignTokens.Space.rowTrail)
            .frame(maxWidth: .infinity)
            .frame(height: (sidebar ? DesignTokens.Size.agentRow : DesignTokens.Size.agentRowPhone) * max(1, textScale),
                   alignment: .center)
            // The divider starts where the text starts, not under the avatar, and is one
            // device pixel. The open row's highlight replaces it, and the row above the open
            // row drops its own so no line touches the highlight.
            .overlay(alignment: .bottom) {
                if !isOpen && separator {
                    Rectangle().fill(Palette.hairline).frame(height: 1 / displayScale)
                        .padding(.trailing, DesignTokens.Space.rowTrail)
                }
            }
        }
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.selection, style: .continuous).fill(Palette.surfaceRaised)
                .padding(.horizontal, DesignTokens.Size.selectionInset)
                .opacity(isOpen ? 1 : 0)
                .animation(AppMotion.fade(reduceMotion: reduceMotion, duration: 0.14), value: isOpen)
        }
        .contentShape(Rectangle())
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }

    /// The no-account and stale pills, after the name: neutral pills, never a status fill.
    @ViewBuilder
    private var markers: some View {
            // The recorded account is gone from the registry, so this agent REFUSES to
            // resume rather than come back on the default account and write to the wrong
            // transcript. A person has to re-register the account, so it is a pill with
            // text, not a colour cue: the died dot and words, never colour alone.
            if row.info.hasUnresolvedAccount {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    StatusDot(.died)
                    Text("no account")
                        .font(Typography.app(DesignTokens.Text.MarkerPill.size, DesignTokens.Text.MarkerPill.weight))
                        .foregroundStyle(Palette.text)
                }
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(Palette.surfaceRaised))
                .overlay(Capsule().stroke(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
            }
            // A DEGRADED peer (the daemon's 1 to 2 missed polls) still renders a live
            // status badge, and `resolvedGroup` can surface a LAST-KNOWN blocked row into
            // needs-you, so without a marker a stale guess reads exactly like a colleague
            // genuinely waiting. Mark the row instead of suppressing the badge: hiding the
            // needs-you signal would be the worse error of the two.
            if row.showsUnconfirmedMarker {
                Text("stale")
                    .font(Typography.app(DesignTokens.Text.MarkerPill.size, DesignTokens.Text.MarkerPill.weight))
                    .foregroundStyle(Palette.textDim)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Palette.textDim.opacity(0.12)))
                    // The LABEL is replaced for VoiceOver, so the visible word "stale" is no
                    // longer findable by label. Carry an explicit identifier as well, which is
                    // what the UI receipt asserts on. Without it the receipt failed on its
                    // first CI run looking for a label that the modifier above had overwritten.
                    .accessibilityIdentifier("agent-row-stale-marker")
                    .accessibilityLabel(Text("status not confirmed on the last poll"))
            }
            if !row.info.isUnreachable && row.info.isHibernated {
                AgentSleepingIcon(info: row.info)
            }
    }

    /// "folder · activity": folder is the last path component of the working folder, activity
    /// is the stripped terminal title. Either may be missing; the pane id is the
    /// last resort so a row is never subtitle-less.
    static func subtitle(_ info: AgentInfo) -> String {
        let folder = info.workingDirectory
            .map { URL(fileURLWithPath: $0).lastPathComponent }
            .flatMap { $0.isEmpty || $0 == "/" ? nil : $0 }
        switch (folder, info.activityText) {
        case let (f?, a?): return "\(f) · \(a)"
        case let (f?, nil): return f
        case let (nil, a?): return a
        case (nil, nil): return info.paneID
        }
    }
}

/// A sleeping (hibernated) agent's row marker: one moon icon after the name, no pill, so a
/// narrow row never wraps it. VoiceOver reads the full "Sleeping · since 06:11".
struct AgentSleepingIcon: View {
    let info: AgentInfo

    var body: some View {
        Image(systemName: "moon.zzz.fill")
            .font(.system(size: 13 * Typography.scale, weight: .semibold))
            .foregroundStyle(Palette.textDim)
            .accessibilityElement()
            .accessibilityIdentifier("agent-row-sleeping-\(info.paneID)")
            .accessibilityLabel(Text(AgentHibernation.headerLabel(sinceUnixMs: info.hibernatedSinceUnixMs)))
    }
}

/// One agent's pane: a styled header, the folded monospace output, and the input
/// surface (a control-key row with a Return cap, and a reply box). Input goes
/// through HerdrKit's InputRouter so intent-mode prompts submit while shell/TUI
/// keys pass through literally — the "send intent, not keystrokes" contract, not
/// a raw byte pipe. Answering a blocked agent is by typing the choice + Return;
/// there are deliberately no Approve/Reject buttons (a fixed 1/2 mapping cannot be
/// verified against an agent-specific menu — structured menu actions are a follow-up).
/// A LEFT-EDGE swipe-back for a view whose nav bar is hidden (which disables UIKit's
/// default interactive-pop). The recognizer is attached to a SHARED ANCESTOR (the window),
/// with a delegate that recognizes SIMULTANEOUSLY with everything, so it coexists with the
/// terminal scroll + the buttons rather than carving a touch dead-zone. This view itself
/// never intercepts a touch (`hitTest` → nil). Fires `action` (dismiss) on a committed
/// rightward edge swipe; removes the recognizer on teardown.
struct EdgeSwipeBack: UIViewRepresentable {
    let action: () -> Void
    func makeCoordinator() -> Coord { Coord(action: action) }
    func makeUIView(context: Context) -> UIView {
        let v = PassthroughView()
        DispatchQueue.main.async { context.coordinator.attach(from: v) }
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) { context.coordinator.action = action }
    static func dismantleUIView(_ uiView: UIView, coordinator: Coord) { coordinator.detach() }

    final class Coord: NSObject, UIGestureRecognizerDelegate {
        var action: () -> Void
        private weak var host: UIView?
        private var edge: UIScreenEdgePanGestureRecognizer?
        /// Set once `detach` runs so a still-QUEUED attach retry (attach defers via
        /// DispatchQueue.main.async while the window is nil) no-ops instead of installing a
        /// recognizer onto the window that nothing will ever remove. Without this the pane's
        /// in-place agent swaps — which dismantle+remake this overlay on every swipe — could
        /// leak an orphaned edge recognizer per swap.
        private var detached = false
        init(action: @escaping () -> Void) { self.action = action }
        func attach(from v: UIView) {
            guard !detached, edge == nil else { return }
            guard let window = v.window else {   // not in the hierarchy yet — retry next runloop
                DispatchQueue.main.async { [weak self, weak v] in
                    guard let self, !self.detached, let v else { return }
                    self.attach(from: v)
                }
                return
            }
            let g = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(fired(_:)))
            g.edges = .left
            g.delegate = self
            window.addGestureRecognizer(g)
            host = window; edge = g
        }
        func detach() { detached = true; if let g = edge { host?.removeGestureRecognizer(g) }; edge = nil; host = nil }
        @objc func fired(_ gr: UIScreenEdgePanGestureRecognizer) {
            guard gr.state == .ended, let v = gr.view else { return }
            if gr.translation(in: v).x > 40 || gr.velocity(in: v).x > 300 { action() }   // real swipe, not a twitch
        }
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
    /// Never intercepts touches — the recognizer lives on the window, not this view.
    final class PassthroughView: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
    }
}

struct ComposerTextField: UIViewRepresentable {
    @Binding var text: String
    let isEnabled: Bool
    let isFocused: Bool
    let onFocusChange: (Bool) -> Void
    var isPresented = true
    var placeholder = "Type a reply…"
    var accessibilityIdentifier = "terminal-reply-input"
    var capitalization: UITextAutocapitalizationType = .none
    var autocorrection: UITextAutocorrectionType = .no
    var onChange: (String, String) -> Void = { _, _ in }
    var onReturn: ((String) -> Void)?
    var onCommandReturn: (() -> Void)?
    var onPasteFile: ((NSItemProvider) -> Bool)?
    /// The pull-to-expand editor's height; nil lets the field size itself to its text,
    /// up to `ComposerStyle.visibleLines`.
    var fixedHeight: CGFloat?
    /// UTF-16 ranges of `text` drawn in `Palette.brand` (Gram's addressing @mention). Empty
    /// (the terminal) never touches the text storage.
    var accentRanges: [NSRange] = []
    /// The caret (the end of the selection) as a UTF-16 offset into the field's text, with
    /// that text's UTF-16 length, whenever the reader moves it or types; an unchanged pair is
    /// reported once. Nil (the terminal) reports nothing. Setting it also keeps the caret's
    /// distance from the end of the text when the host replaces the text (Gram's @
    /// completion), instead of only following the end.
    var onSelectionChange: ((_ offset: Int, _ textLength: Int) -> Void)?
    /// A list the field drives from a hardware keyboard while it is open (Gram's @-mention
    /// list): Up and Down move its highlight, Return picks, Esc closes. Nil (no list open)
    /// leaves those keys to the text view.
    var listKeys: ListKeys?
    /// Where the caret goes when the host replaces the text, counted in UTF-16 units from the
    /// end (Gram's @ completion: after the name it inserted); nil keeps its distance from the
    /// end, as `onSelectionChange` describes.
    var placeCaretFromEnd: Int?

    /// Each key is the list's only while its action is set; Esc always is.
    struct ListKeys {
        /// Up and Down; nil when the list has no row to move to ("No agents match").
        var up: (() -> Void)?
        var down: (() -> Void)?
        /// Return is the list's only while `canPick` says a row is highlighted, asked when
        /// Return lands, so a highlight that changed since the last update decides it.
        var canPick: () -> Bool
        var pick: () -> Void
        var close: () -> Void
        /// Tab; nil leaves the key to the system.
        var complete: (() -> Void)?
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ReplyTextView {
        let view = ReplyTextView()
        view.onPasteFile = onPasteFile
        view.onCommandReturn = onCommandReturn
        view.listKeys = listKeys
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.textColor = UIColor(Palette.text)
        view.tintColor = UIColor(Palette.text)
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.configureTypography()
        view.autocapitalizationType = capitalization
        view.autocorrectionType = autocorrection
        view.returnKeyType = onReturn == nil ? .default : .send
        // Scrolling is ON at every height (see `refreshScrollMode`); only bouncing tracks
        // whether the content overflows.
        view.isScrollEnabled = true
        view.alwaysBounceVertical = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.updatePlaceholder()
        return view
    }

    func updateUIView(_ view: ReplyTextView, context: Context) {
        context.coordinator.parent = self
        // Selection changes made from here are this update's own, not the reader's.
        view.isApplyingUpdate = true
        defer { view.isApplyingUpdate = false }
        // SwiftUI opacity does not hide the retained UITextView from UIKit/AX.
        // Keep the native editor mounted, but make its visibility match its pane.
        view.isHidden = !isPresented
        // Neither that nor the pane's `accessibilityHidden` takes it out of the tree XCUITest
        // reads: a warm pane's hidden editor answered to the front one's identifier, the two
        // were told apart only by their order, and a composer animation flipped it (#677).
        // So only the presented editor is the reply input.
        view.accessibilityIdentifier = isPresented ? accessibilityIdentifier : nil
        if !isPresented { context.coordinator.nativeFocusPendingStateSync = false }
        view.onPasteFile = onPasteFile
        view.onCommandReturn = onCommandReturn
        view.listKeys = listKeys
        view.configureTypography()
        view.setPlaceholder(placeholder)
        if view.text != text {
            context.coordinator.scheduleTextUpdate(in: view)
        } else {
            context.coordinator.applyCaretRequest(in: view)
        }
        view.applyAccents(accentRanges)
        if view.fixedHeight != fixedHeight {
            view.fixedHeight = fixedHeight
            view.invalidateIntrinsicContentSize()
            view.refreshScrollMode()
        }
        view.isEditable = isEnabled
        if isFocused && isPresented {
            context.coordinator.nativeFocusPendingStateSync = false
            if !view.isFirstResponder { context.coordinator.scheduleFocus(in: view) }
        } else if view.isFirstResponder, !context.coordinator.nativeFocusPendingStateSync {
            view.resignFirstResponder()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ReplyTextView,
                      context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let natural = uiView.fittingHeight(for: width)
        return CGSize(
            width: width,
            height: min(max(natural, uiView.minimumHeight), uiView.maximumHeight))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerTextField
        /// A native tap reaches UIKit before SwiftUI commits the FocusState update.
        /// Keep that responder alive through text-binding renders until the true state arrives.
        var nativeFocusPendingStateSync = false

        private var textUpdateScheduled = false
        private var focusScheduled = false
        init(_ parent: ComposerTextField) {
            self.parent = parent
        }

        /// A new first responder makes SwiftUI read the page's view graph. Inside `updateUIView`
        /// that graph is still updating, and the read can spin forever: take the focus after the pass.
        func scheduleFocus(in view: ReplyTextView) {
            guard !focusScheduled else { return }
            focusScheduled = true
            Task { @MainActor [weak self, weak view] in
                guard let self else { return }
                self.focusScheduled = false
                guard let view, self.parent.isFocused, self.parent.isPresented, !view.isFirstResponder else { return }
                view.isApplyingUpdate = true
                defer { view.isApplyingUpdate = false }
                view.becomeFirstResponder()
                // The state asked for this focus; no native tap waits for it.
                self.nativeFocusPendingStateSync = false
            }
        }

        /// A layout pass can carry a binding snapshot from before the latest native edit.
        /// Read the live binding off that pass instead of replacing newer UIKit text with it.
        func scheduleTextUpdate(in view: ReplyTextView) {
            guard !textUpdateScheduled else { return }
            textUpdateScheduled = true
            Task { @MainActor [weak self, weak view] in
                guard let self else { return }
                self.textUpdateScheduled = false
                guard let view else { return }
                let text = self.parent.text
                guard view.text != text else { return }
                view.isApplyingUpdate = true
                defer { view.isApplyingUpdate = false }
                // Dictation and restored drafts follow the end; an edit elsewhere keeps
                // its offset from the end, as it did before deferring synchronization.
                let oldLength = (view.text as NSString).length
                let caretFromEnd = oldLength - NSMaxRange(view.selectedRange)
                let followsEnd = view.selectedRange.location >= oldLength
                view.attributedText = NSAttributedString(string: text, attributes: view.composerAttributes)
                view.typingAttributes = view.composerAttributes
                view.accentsReset()
                self.reportedCaret = nil
                view.updatePlaceholder()
                view.invalidateIntrinsicContentSize()
                view.refreshScrollMode()
                self.appliedCaretRequest = self.parent.placeCaretFromEnd
                if let requested = self.parent.placeCaretFromEnd {
                    let length = (text as NSString).length
                    view.selectedRange = NSRange(location: min(length, max(0, length - requested)), length: 0)
                    view.requestCaretReveal()
                } else if followsEnd {
                    view.selectedRange = NSRange(location: (text as NSString).length, length: 0)
                    view.requestCaretReveal()
                } else if self.parent.onSelectionChange != nil {
                    let length = (text as NSString).length
                    view.selectedRange = NSRange(location: min(length, max(0, length - caretFromEnd)), length: 0)
                    view.requestCaretReveal()
                }
                view.applyAccents(self.parent.accentRanges)
            }
        }
        func textViewDidBeginEditing(_ textView: UITextView) {
            nativeFocusPendingStateSync = true
            parent.onFocusChange(true)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            nativeFocusPendingStateSync = false
            // `resignFirstResponder()` and `isEditable = false` both run from INSIDE
            // updateUIView and both end editing synchronously, so writing the focus binding
            // straight through from here mutates SwiftUI state during its own update pass
            // ("Modifying state during view update, this will cause undefined behavior").
            // Hop off the pass, and skip the write when the declared state already agrees —
            // @State has no same-value short circuit, so an equal write still publishes.
            guard parent.isFocused else { return }
            let notify = parent.onFocusChange
            Task { @MainActor in notify(false) }
        }

        func textViewDidChange(_ textView: UITextView) {
            let old = parent.text
            let new = textView.text ?? ""
            parent.text = new
            parent.onChange(old, new)
            (textView as? ReplyTextView)?.updatePlaceholder()
            textView.invalidateIntrinsicContentSize()
            (textView as? ReplyTextView)?.refreshScrollMode()
            (textView as? ReplyTextView)?.requestCaretReveal()
            reportSelection(of: textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            reportSelection(of: textView)
        }

        /// The last caret offset and text length reported, so an unchanged pair is not
        /// reported again. Forgotten when the host replaces the text: the host then holds its
        /// own idea of the caret, and the reader's next move must reach it even if equal.
        var reportedCaret: (offset: Int, length: Int)?

        /// The `placeCaretFromEnd` already applied, so a request moves the caret once and the
        /// reader's own moves afterwards stand. Forgotten when the host stops asking.
        private var appliedCaretRequest: Int?

        /// Applies a caret request that came without a text change: a completion whose text
        /// is the draft as it was (the name was already typed in full) still puts the caret
        /// after the name, where Return then ends the line instead of splitting the mention.
        func applyCaretRequest(in view: ReplyTextView) {
            guard let requested = parent.placeCaretFromEnd else {
                appliedCaretRequest = nil
                return
            }
            guard requested != appliedCaretRequest else { return }
            appliedCaretRequest = requested
            let length = (view.text as NSString).length
            view.selectedRange = NSRange(location: min(length, max(0, length - requested)), length: 0)
            reportedCaret = nil
            view.requestCaretReveal()
        }

        private func reportSelection(of textView: UITextView) {
            guard let onSelectionChange = parent.onSelectionChange,
                  (textView as? ReplyTextView)?.isApplyingUpdate != true else { return }
            let caret = NSMaxRange(textView.selectedRange)
            let length = ((textView.text ?? "") as NSString).length
            guard reportedCaret?.offset != caret || reportedCaret?.length != length else { return }
            reportedCaret = (caret, length)
            onSelectionChange(caret, length)
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange,
                      replacementText replacement: String) -> Bool {
            guard replacement == "\n", let onReturn = parent.onReturn else { return true }
            onReturn(textView.text ?? "")
            return false
        }
    }

    final class ReplyTextView: UITextView {
        var onPasteFile: ((NSItemProvider) -> Bool)?
        var onCommandReturn: (() -> Void)?
        var listKeys: ListKeys?
        private lazy var sendKeyCommand: UIKeyCommand = {
            let command = UIKeyCommand(input: "\r", modifierFlags: .command, action: #selector(commandReturn))
            command.wantsPriorityOverSystemBehavior = true
            return command
        }()
        /// Up and Down for a `listKeys` that can move and Return for one that can pick, ahead of
        /// the text view's own caret and newline handling; Esc for any open list.
        private lazy var listMoveCommands: [UIKeyCommand] = [
            Self.priorityCommand(UIKeyCommand.inputUpArrow, #selector(listUp)),
            Self.priorityCommand(UIKeyCommand.inputDownArrow, #selector(listDown)),
        ]
        private lazy var listPickCommand = Self.priorityCommand("\r", #selector(listPick))
        private lazy var listCloseCommand = Self.priorityCommand(UIKeyCommand.inputEscape, #selector(listClose))
        private lazy var listCompleteCommand = Self.priorityCommand("\t", #selector(listComplete))

        private static func priorityCommand(_ input: String, _ action: Selector) -> UIKeyCommand {
            let command = UIKeyCommand(input: input, modifierFlags: [], action: action)
            command.wantsPriorityOverSystemBehavior = true
            return command
        }

        override var keyCommands: [UIKeyCommand]? {
            var commands = super.keyCommands ?? []
            // The voice shortcut, ahead of the text system: an ⌥ or ⌃ combination would
            // otherwise type a character or switch the input source here.
            if let voice = VoiceKeyboardShortcutStore.shared.keyCommand(action: #selector(voiceShortcut)) {
                commands.append(voice)
            }
            if onCommandReturn != nil { commands.append(sendKeyCommand) }
            if let listKeys {
                if listKeys.up != nil { commands += listMoveCommands }
                if listKeys.canPick() { commands.append(listPickCommand) }
                commands.append(listCloseCommand)
                if listKeys.complete != nil { commands.append(listCompleteCommand) }
            }
            return commands
        }

        @objc private func commandReturn() { onCommandReturn?() }
        @objc private func voiceShortcut() { VoiceKeyboardShortcutStore.shared.toggleCapture() }
        @objc private func listUp() { listKeys?.up?() }
        @objc private func listDown() { listKeys?.down?() }
        @objc private func listPick() { listKeys?.pick() }
        @objc private func listClose() { listKeys?.close() }
        @objc private func listComplete() { listKeys?.complete?() }
        private let placeholder = UILabel()
        private(set) var lineHeight: CGFloat = 24
        var fixedHeight: CGFloat?
        var minimumHeight: CGFloat { fixedHeight ?? lineHeight }
        var maximumHeight: CGFloat { fixedHeight ?? lineHeight * CGFloat(ComposerStyle.visibleLines) }
        private(set) var composerAttributes: [NSAttributedString.Key: Any] = [:]
        /// True while `updateUIView` runs: selection changes then are the host's own.
        var isApplyingUpdate = false
        /// The accent ranges last drawn and the text they were drawn on (see `applyAccents`).
        private var appliedAccents: [NSRange] = []
        private var accentedText = ""

        /// The text was replaced with plain attributes: nothing is drawn in the accent now.
        func accentsReset() {
            appliedAccents = []
            accentedText = ""
        }

        /// Draws `ranges` in `Palette.brand` and the rest in the text colour, in place in the
        /// text storage, so the selection, the undo stack and the scroll position stay. Redrawn
        /// only when the ranges change, or the text changed under drawn ranges (a character
        /// typed right after a mention takes its colour from it). Skipped during IME
        /// composition. With no ranges drawn or asked for, the storage is never touched.
        func applyAccents(_ ranges: [NSRange]) {
            guard markedTextRange == nil else { return }
            let current = text ?? ""
            guard ranges != appliedAccents || (!ranges.isEmpty && current != accentedText) else { return }
            let length = (current as NSString).length
            textStorage.beginEditing()
            textStorage.addAttribute(.foregroundColor, value: UIColor(Palette.text),
                                     range: NSRange(location: 0, length: length))
            for range in ranges where NSMaxRange(range) <= length {
                textStorage.addAttribute(.foregroundColor, value: UIColor(Palette.brand), range: range)
            }
            textStorage.endEditing()
            typingAttributes = composerAttributes
            appliedAccents = ranges
            accentedText = current
        }

        override init(frame: CGRect, textContainer: NSTextContainer?) {
            super.init(frame: frame, textContainer: textContainer)
            placeholder.textColor = UIColor(Palette.textDim)
            placeholder.translatesAutoresizingMaskIntoConstraints = false
            addSubview(placeholder)
            NSLayoutConstraint.activate([
                placeholder.leadingAnchor.constraint(equalTo: leadingAnchor),
                placeholder.topAnchor.constraint(equalTo: topAnchor),
            ])
        }

        func configureTypography() {
            let size = ComposerStyle.fontSize * Typography.scale
            guard font?.pointSize != size || lineHeight != ComposerStyle.lineHeight || composerAttributes.isEmpty
            else { return }
            composerAttributes = ComposerTextMetrics.attributes()
            let face = composerAttributes[.font] as? UIFont ?? .systemFont(ofSize: size)
            let selection = selectedRange
            attributedText = NSAttributedString(string: text ?? "", attributes: composerAttributes)
            accentsReset()
            typingAttributes = composerAttributes
            selectedRange = selection
            lineHeight = ComposerStyle.lineHeight
            placeholder.font = face
        }

        func setPlaceholder(_ text: String) {
            placeholder.attributedText = NSAttributedString(
                string: text,
                attributes: composerAttributes.merging([.foregroundColor: UIColor(Palette.textDim)]) { _, new in new })
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }
        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if onPasteFile != nil, action == #selector(paste(_:)), PastedFile.pasteboardType() != nil {
                return true
            }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            guard onPasteFile != nil else {
                super.paste(sender)
                return
            }
            // Text wins when the pasteboard carries both. Copying an image out of Safari
            // registers a URL alongside the image, and a composer that swallowed the item
            // as a file dropped the text the user was actually after.
            //
            // A FILE URL overrides that: Finder and Files put the path on the pasteboard
            // beside the file, so deferring to text there pasted "/Users/…/main.pdf" and
            // attached nothing — which is exactly how Command-V looked broken on Mac and
            // iPad.
            if PastedFile.pasteboardHasFileURL() {
                if let type = PastedFile.pasteboardType(),
                   let provider = UIPasteboard.general.itemProviders.first(where: {
                       $0.hasItemConformingToTypeIdentifier(type.identifier)
                   }) {
                    _ = onPasteFile?(provider)
                }
                // Consumed either way. A decline here means the cap, a load already in
                // flight, or a pane with no named agent — each of which says so in the
                // note. Falling through would ALSO drop the path into the composer, which
                // is the outcome this whole change exists to remove.
                return
            }
            if !UIPasteboard.general.hasStrings, let type = PastedFile.pasteboardType(),
               let provider = UIPasteboard.general.itemProviders.first(where: {
                   $0.hasItemConformingToTypeIdentifier(type.identifier)
               }),
               onPasteFile?(provider) == true
            {
                return
            }
            super.paste(sender)
        }

        private var shouldRevealCaretAfterLayout = false

        /// The height this text needs at `width`, measured from the STRING — not from
        /// `UITextView.sizeThatFits`.
        ///
        /// `sizeThatFits` on a text view answers differently depending on `isScrollEnabled`
        /// and on how much TextKit has lazily laid out, so while it drove the SwiftUI height
        /// the box could still report a two-line height with three lines of text in it: the
        /// third line — the one being typed — was clipped away, and typing looked like it did
        /// nothing until a fourth line made the view scrollable and dragged the caret back
        /// into view. A layout-independent measurement cannot lag the text.
        func fittingHeight(for width: CGFloat) -> CGFloat {
            let padding = 2 * textContainer.lineFragmentPadding
            let usable = max(1, width - textContainerInset.left - textContainerInset.right - padding)
            return ComposerTextMetrics.height(of: text ?? "", width: usable)
        }

        /// Scrolling stays ON at every height. It used to be toggled with the content, which
        /// meant the caret could not be scrolled into view in exactly the state where it had
        /// gone out of view. Bouncing is what actually tracks the content, and a content that
        /// fits is pinned back to the top so a stale offset can never blank the field.
        func refreshScrollMode() {
            guard bounds.width > 0, bounds.height > 0 else { return }
            // While the composer grows, UIKit may have a smaller viewport than our
            // eventual maximum. Don't undo a caret reveal on the next layout pass.
            let overflows = fittingHeight(for: bounds.width) > bounds.height + 0.5
            if alwaysBounceVertical != overflows { alwaysBounceVertical = overflows }
            if !overflows, contentOffset.y != 0 {
                setContentOffset(.zero, animated: false)
            }
        }

        func requestCaretReveal() {
            shouldRevealCaretAfterLayout = true
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            refreshScrollMode()
            guard shouldRevealCaretAfterLayout else { return }
            shouldRevealCaretAfterLayout = false
            guard let selection = selectedTextRange else { return }
            let caret = caretRect(for: selection.end).insetBy(dx: 0, dy: -4)
            scrollRectToVisible(caret, animated: false)
        }


        func updatePlaceholder() {
            placeholder.isHidden = !text.isEmpty
        }
    }
}

/// One agent's live terminal + controls. Its identity (pane id, per-pane @State, terminal
/// stream) is fixed for its lifetime — it is hosted MOUNTED by `PaneKeepAliveContainer` and
/// never torn down while its slot exists, so reopening it (and swiping/paging to it) is
/// instant, with scroll position and any typed draft preserved. `onNavigate` reports a
/// horizontal swipe (+1 next / -1 previous) up to the container, which fronts the neighbour;
/// `isForeground` drives the PTY width-lock hand-off when the pane hides/shows.
struct TerminalPaneContent: View {
    let client: HerdrClient
    let paneID: String
    let title: String
    let onNavigate: (Int) -> Void
    /// True while this pane is the one on screen. Drives the PTY-lock release/re-take
    /// (via `LiveTerminalView.isForeground`) and a status refresh on re-show; a
    /// backgrounded keep-mounted pane stays warm but drops the keyboard and stops holding
    /// the width-lock.
    let isForeground: Bool
    /// Back out to the agents list (header chevron / left-edge swipe). Replaces the old
    /// NavigationStack `dismiss` now that panes live in a keep-alive container, not a push.
    let onClose: () -> Void
    /// Optional opener for a newly created shell terminal from the More menu. Passed directly
    /// through `PaneKeepAliveSlot` (never via `EnvironmentValues`, because a closure is not
    /// `Equatable` and would redraw every kept-alive pane on every home render).
    let onOpenTerminal: ((SessionTerminal) -> Void)?
    let onOpenVoiceSettings: (() -> Void)?
    /// The home's shared plain-shell terminal list, and the machine scope the right toolbar
    /// remembers its tab and terminal under. Passed through `PaneKeepAliveSlot` (compared
    /// there), never through the environment: the home rewrites its environment on every
    /// keyboard frame (`adaptiveLayout`'s GeometryReader), and an environment reader in this
    /// body would redraw every hidden kept-alive pane with it.
    private let sessionTerminals: SessionTerminalsStore?
    private let agentGroups: AgentGroupsStore?
    private let toolsMachineScope: String
    private let ordinaryHerdr: Bool
    /// The reply bar's text. While the page draws, read only by the composer (`ComposerDraftText`).
    @State private var replyDraft: ComposerDraftText
    private var reply: String {
        get { replyDraft.text }
        nonmutating set { replyDraft.text = newValue }
    }
    @StateObject private var composerKeyboard = ComposerKeyboard()
    /// Every staged attachment, in paste order. Each sends as its own gram message and
    /// they are all named by ONE prompt, so the agent gets a single turn that points at
    /// the whole set. Capped at `ComposerStaging.maxAttachments`.
    @State private var replyAttachments: [ComposerAttachment] = []
    /// The ••• "Share with someone" sheet and the guests who hold this agent (the header chip).
    @StateObject private var guestShare = GuestSharePaneModel()
    /// The roster's avatar directory: offers Avatar… in the ⋯ menu when it may edit.
    @Environment(AgentAvatarDirectory.self) private var avatars: AgentAvatarDirectory?
    /// Shared hibernation / wake phases from `TerminalHomeView`, when hosted there.
    @Environment(PaneWakeStore.self) private var wakeStore: PaneWakeStore?
    /// Shared per-pane live `AgentInfo` from `TerminalHomeView`, when hosted there.
    @Environment(PaneAgentStore.self) private var paneAgentStore: PaneAgentStore?
    /// Local fallback wake phase when `TerminalPaneContent` is hosted standalone.
    @State private var localWakePhase: AgentWakePhase
    @State private var editingAvatar = false
    /// Pastes, picks and drops still loading, in turn: a drop waits for a slow paste or
    /// photo, and Send waits for them all.
    @State private var replyLoads = ComposerLoadLine()
    private var loadingReplyAttachment: Bool { replyLoads.isLoading }
    /// The paperclip's attach sheet (`composerAttachPicker`), the third way in beside
    /// paste and drag-and-drop.
    @State private var showReplyAttachSheet = false
    /// Uploads each staged attachment as it is added, so Send only posts and prompts; its
    /// per-file progress drives the chips. Released with the pane, which abandons the draft.
    @State private var replyUploader = ComposerUploader()
    /// The file being posted, while a send runs.
    @State private var replySendingAttachmentID: UUID?
    @State private var replyFailedAttachmentID: UUID?
    /// The agent this pane hosts (drives identity, status badge, and input mode).
    /// Seeded from the caller's list context, then RE-RESOLVED from agent.list on
    /// every refresh so status + input mode track the LIVE pane instead of freezing
    /// at open time. Nil until the server names an agent for this pane — input
    /// stays rawKeys (the safe reading) until then. This live re-resolution is what
    /// lets a freshly-spawned agent flip rawKeys→intent once its composer appears,
    /// so a pre-filled task sends as a proper prompt.
    @State private var agent: AgentInfo?
    /// The omp Chat view (#481): its conversation, kept across Chat ↔ Terminal switches.
    @StateObject private var chatModelOwner: ChatModelOwner
    private var chatModel: ChatModel { chatModelOwner.model }
    /// The agent's Topics (jerryfane/herdr#475): its list, open topic and their chats, kept
    /// across switches like the Chat's.
    @StateObject private var topicsModel: TopicsModel
    /// The switch position: Settings' default, or this agent's last choice this session.
    @State private var mode: ChatPreference.Mode
    /// Device-wide preference: show every step, command and path in chat (default: simple view).
    @AppStorage(ChatPreference.showDetailsKey) private var showDetails = ChatPreference.defaultShowDetails
    /// Device-wide preference: fold neighbouring agent messages into one line until opened (default: on).
    @AppStorage(ChatPreference.foldAgentMessagesKey) private var foldAgentMessages = ChatPreference.defaultFoldAgentMessages
    /// The machine answers `agent.transcript` (ping `agent_transcript`), from the client's
    /// capabilities (learned once per connection by the home screen).
    @State private var transcriptCapable = false
    /// The machine serves Antigravity CLI (`agy`) conversations via `agent.transcript`
    /// (ping `transcript_agy`), from the same capabilities.
    @State private var transcriptAgyCapable = false
    /// The machine serves Claude Code (`claude`) conversations via `agent.transcript`
    /// (ping `transcript_claude`), from the same capabilities.
    @State private var transcriptClaudeCapable = false
    /// The machine serves Codex (`codex`) conversations via `agent.transcript`
    /// (ping `transcript_codex`), from the same capabilities.
    @State private var transcriptCodexCapable = false
    /// The machine serves omp agents' topics (ping `agent_topics`), from the same capabilities.
    @State private var topicsCapable = false
    /// The machine runs omp's "/" commands from Chat (`agent_commands`).
    @State private var commandsCapable = false
    /// The machine can sign omp in from here (`agent_signin`); asked when omp has no login.
    @State private var signInCapable: Bool?
    /// `transcriptCapable` has its answer (or the capability check failed).
    @State private var capabilitiesResolved = false
    /// Per-agent push mute, toggled from the header's ⋯ menu (keyed by this pane's
    /// public id — the same id the push payload carries).
    @ObservedObject private var mute = MuteStore.shared
    /// A drag is hovering the reply bar, so the target says so before the drop lands.
    @State private var replyDropTargeted = false
    /// A FILE drag is hovering the terminal (#575), which drops into the same reply.
    @State private var terminalDropTargeted = false
    @State private var sending = false
    /// Counts Chat sends accepted here: each plays the Send press (`ChatSendPress`).
    @State private var sendPresses = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The overlay sidebar owns the window's leading-edge drag (`SidebarSlide.openDrag`), so
    /// this pane must not also install its window-level `EdgeSwipeBack`. Passed through
    /// `PaneKeepAliveSlot` (compared there), never through the environment: the home rewrites
    /// its environment on every keyboard frame (`adaptiveLayout`'s GeometryReader), and an
    /// environment reader in this body would redraw every hidden kept-alive pane with it.
    private let sidebarOwnsLeadingEdge: Bool
    /// Keycap writes share one ordered drain; prompt/attachment sends retain their
    /// own in-flight guard without throttling a rapid run of terminal keys.
    @State private var keyQueue = TerminalKeyQueue()
    @State private var creatingMenuTerminal = false
    @State private var actionNote: String?
    /// Monotonic token bumped on every `setActionNote` call so one-shot recovery actions
    /// (such as inline "Press Enter") stay bound to the exact notice they came from.
    @State private var actionNoteEpoch = 0
    /// Monotonic token bumped only when a new prompt/text send begins (never by unrelated
    /// note updates such as attach completion or key caps) so background prompt verification
    /// drops its notice only when superseded by a newer send (#1467).
    @State private var promptSendEpoch = 0
    /// Whether `actionNote` reports text left unsubmitted in the agent's composer
    /// (`agent_prompt_unsubmitted`), so Chat mode can offer an inline "Press Enter" action.
    @State private var actionNoteLeftInComposer = false
    /// Synchronous one-shot claim for the inline "Press Enter" recovery action: set true on
    /// tap before queueing `\r` so repeat taps cannot queue a second CR, and restored only on
    /// a definite non-write.
    @State private var actionNoteRecoveryClaimed = false
    /// Outgoing chat bubble id whose send produced `actionNote`, if any. Once that bubble is
    /// positively matched in the transcript (`chatModel.matchedOutgoingIDs`), the notice clears.
    @State private var actionNoteOutgoingID: String?
    /// Background post-write submission verification tasks keyed by send token, cancelled on disappear.
    @State private var promptVerifyTasks: [UUID: Task<Void, Never>] = [:]
    /// In-flight guard for the [Switch] banner action, so repeated taps don't queue multiple
    /// `/tui default` prompts (the reply box's send is gated by `sending`; this is its analogue).
    @State private var switchingTui = false
    /// True when the pane was opened with a pre-filled task (a just-spawned agent).
    /// While true, the manual send is DISABLED and `deliverPrefillIfNeeded` polls
    /// until the agent is promptable, then delivers the task as a prompt. This is
    /// what closes the early-tap hazard: a just-started pane is a booting shell, so
    /// tapping send in rawKeys would type the task literally and a later Return
    /// would EXECUTE it as a shell command — the task must go through agent.prompt,
    /// never send_text.
    @State private var pendingPrefill: Bool
    /// True while `deliverPrefillIfNeeded` is actively polling. The manual Send is
    /// withheld during this window (the auto-loop owns delivery); once it stops
    /// (delivered or timed out) the button re-enables — but ALWAYS routes a pending
    /// pre-fill through the prompt-only path, never rawKeys.
    @State private var autoDelivering = false
    /// Bumped by the header refresh button to RECONNECT the pane: changing the id below re-creates
    /// the LiveTerminalView (new Coordinator → a fresh pane.stream over a new connection, re-seeded
    /// from the current server state). Useful when the stream has gone stale or its connection dropped.
    @State private var streamGen = 0
    /// Terminal font size preference (points), app-wide via UserDefaults. Read here to
    /// drive `LiveTerminalView.fontSize` (applied in-place, no view recreation) and
    /// mutated by ⌘± and the ⋯ "Text size" control. Clamped to [9, 24].
    @AppStorage("terminal.fontSize") private var terminalFontSize: Double = 12.5
    @AppStorage(ChatTextSize.storageKey) private var chatFontSize = ChatTextSize.defaultPoints
    /// Settings › Typing › Instant typing, handed to `LiveTerminalView.predictiveEcho`.
    @AppStorage(PredictiveEchoSetting.key) private var predictiveEcho = PredictiveEchoSetting.defaultValue
    /// App foreground/background phase. On return to `.active` the front pane's
    /// live `pane.stream` has stalled (no network while backgrounded) and
    /// reconnects from the live tail, missing output produced while away — so we
    /// reseed the front pane from durable scrollback (issue #62 follow-up).
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var paneSizeClass
    /// Set when the app actually goes `.background`, so the reseed on the next
    /// `.active` fires only after a real background — not a transient `.inactive`
    /// (Control Center / a notification banner), which would flash needlessly.
    /// Also the terminal's `sceneBackgrounded`: while set, the pane hands its PTY width
    /// claim back so another device viewing the agent is not held at this one's width
    /// while the app is suspended. A transient `.inactive` keeps the claim.
    @State private var wasBackgrounded = false
    /// The live terminal's stream-liveness box. A `@State` reference type, so it SURVIVES
    /// a `streamGen` remount and keeps reading the same stream's evidence across one.
    @State private var terminalLiveness = StreamLiveness()
    /// Shared handle to the mounted pane's `PaneInputSender` so control-bar keycaps
    /// ride `pane.input.stream` in order alongside direct keyboard input.
    @State private var terminalInput = TerminalInputBox()
    /// Preserve this chat's choice when the panel closes; shells belong to the host.
    @State private var selectedToolTerminal: String?
    /// One-shot Ctrl shared by direct terminal input and the reply field. Native
    /// encoding owns direct chords; `handleReplyChange` owns reply-field chords.
    @State private var ctrlArmed = false
    /// One-shot Ctrl scoped to the chat side-panel terminal so arming it there never
    /// alters text typed in the chat reply field.
    @State private var sideCtrlArmed = false
    /// True while dictating into the reply: disables the field (so typing can't be
    /// overwritten by the next partial) and suppresses the ctrl-chord interception (so a
    /// single-char dictation partial can't be misread as a control chord).
    @State private var replyDictating = false
    /// Focus of the reply field, so the software keyboard can be DISMISSED — via the
    /// keyboard-toolbar chevron or a tap on the (read-only) terminal.
    @State private var replyFocused = false
    /// Terminal-input focus is explicit on touch devices. A terminal tap enables
    /// direct PTY typing; reply submission and keyboard collapse clear it so the
    /// software keyboard can genuinely dismiss instead of immediately moving focus
    /// back to the terminal.
    @State private var terminalInputFocused = false
    /// Incremented by the collapse chevron to request a DELIBERATE collapse. Without it a
    /// deliberate collapse is indistinguishable from any other pass where the terminal simply does
    /// not want key focus, and the resign is refused while a selection is held.
    ///
    /// A TOKEN, not a bool set for "the next pass" — see `LiveTerminalView.consumeCollapse`. The
    /// bool version cleared itself in `DispatchQueue.main.async`, which drains BEFORE SwiftUI's
    /// update flush, so the pane read it as already false and the collapse never happened.
    @State private var terminalCollapseToken = 0
    /// Incremented to ask the pane to jump to its newest output. LiveTerminalView
    /// performs exactly one jump per increment.
    @State private var jumpToTailToken = 0
    /// Bumped whenever the host itself delivers input to the pane (a control-bar
    /// keycap, a raw sequence cap). Those buttons live OUTSIDE the terminal surface, so
    /// the view's own touch and key paths never see them: without this the retained
    /// resize frame stayed up while their bytes reached the agent, and an input that
    /// produced no redraw looked ignored. Reported by review at d750df7.
    @State private var userInputToken = 0
    /// False while the pane is scrolled away from its newest output. Drives the
    /// "Latest" pill. Starts true so the pill stays hidden until the reader scrolls.
    @State private var terminalAtTail = true
    /// What the terminal's top history capsule shows: loading, the load-earlier offer, or nothing.
    @State private var terminalHistoryPaging = TerminalHistoryPaging.hidden
    /// Bumped by the capsule's "Load earlier output" tap; the terminal pages once per bump.
    @State private var loadEarlierHistoryToken = 0
    /// The terminal's current height: the room the composer grows over.
    @State private var terminalHeight: CGFloat = 0
    /// The floating header's height (bar, switch and banner), measured: the terminal starts
    /// below it and the chat's rows begin below it, then scroll on up under its glass.
    @State private var headerInset: CGFloat = 0
    /// The note and quick-key row above the composer (Terminal mode). With the composer's
    /// resting row and `chatNoteHeight`, the only layout height the bottom block reserves.
    @State private var bottomChromeHeight: CGFloat = 0
    /// Height of the quiet centered Notice N3 caption below the composer in Chat mode.
    @State private var chatNoteHeight: CGFloat = 0
    /// The sign-in card above the composer, 0 without one. It takes its room from the chat, so
    /// the newest messages stay above it.
    @State private var setupCardHeight: CGFloat = 0
    /// The chat or terminal and the bottom block together, whatever the card takes of it.
    @State private var pageHeight: CGFloat = 0
    private var totalBottomChromeHeight: CGFloat {
        bottomChromeHeight + (showingChat ? chatNoteHeight + setupCardHeight : 0)
    }
    private static let replyBarTopPadding: CGFloat = 4
    private static let replyBarBottomPadding: CGFloat = 8
    /// The layout height the bottom block reserves: its chrome and the composer's resting row.
    private var bottomSlotHeight: CGFloat {
        totalBottomChromeHeight + ComposerStyle.restingHeight + Self.replyBarTopPadding + Self.replyBarBottomPadding
    }
    /// The bottom block as drawn: the composer grows upward out of its slot, over the chat.
    @State private var bottomBlockHeight: CGFloat = 0
    /// How far the composer covers the chat's bottom: the block above its slot. The chat's rows
    /// sample it (`chatComposerCover`) and the chat's model holds it as current
    /// (`ChatModel.setComposerCover`), so a row sampled under another cover is not seen.
    private var composerCover: CGFloat { Self.chatCover(block: bottomBlockHeight, slot: bottomSlotHeight) }
    private static func chatCover(block: CGFloat, slot: CGFloat) -> CGFloat { max(0, block - slot) }
    /// Something presented lies over the chat: a sheet, popover, full-screen cover or picker
    /// of this page or its chat reports itself (`coversChat`). No reply is seen under it.
    @State private var chatCovered = false
    /// Something around the pane presents over it (`RootView`, `TerminalHomeView.panesCovered`).
    @Environment(\.chatCoveredAbove) private var chatCoveredAbove
    /// Find-bar state. `findRequest` is nil while the bar is closed, which is also what
    /// clears the highlight — see `LiveTerminalView.performFind`.
    @State private var findOpen = false
    @State private var findTerm = ""
    /// Bumped once per next/previous step. The term alone cannot express "same term,
    /// next match", which is the whole interaction.
    @State private var findGeneration = 0
    @State private var findDirection: FindRequest.Direction = .forward
    /// `(index, total, capped)` from the terminal or the Chat, rendered as "3/17" or "3/500+".
    @State private var findMatches: (Int, Int, Bool) = (0, 0, false)
    @FocusState private var findFocused: Bool
    /// The pane's width: whether Topics fits as a column beside the conversation (`topicsSizeClass`).
    @State private var paneWidth: CGFloat = 0
    @State private var tools = ChatTools()
    @AppStorage("ui.chatToolsWidth") private var preferredToolsWidth = Double(DesignTokens.Size.sidebarDefault)
    @GestureState private var resizingTools: CGFloat?
    @State private var toolsDividerHovered = false
    private static let toolsPanelInset: CGFloat = DesignTokens.Space.stackMedium
    private var toolsMemoryKey: ChatToolsAgentKey {
        ChatToolsAgentKey(machine: toolsMachineScope, paneID: paneID)
    }
    private var canDockTools: Bool {
        paneWidth >= DesignTokens.Size.sidebarMin + TopicsPane.minimumConversationWidth + Self.toolsPanelInset
    }
    private var toolsVisible: Bool { shownMode == .chat && tools.panel.isOpen && isForeground }
    private var toolsWidth: CGFloat? {
        guard toolsVisible, canDockTools, !tools.panel.isFullSize else { return nil }
        let remembered = tools.panel.width.map { CGFloat($0) } ?? CGFloat(preferredToolsWidth)
        return resizingTools ?? boundedToolsWidth(remembered)
    }
    private var phoneToolsSheetPresented: Bool {
        toolsVisible && !canDockTools && scenePhase.mountsChat
    }
    private var phoneToolsSheetBinding: Binding<Bool> {
        Binding(
            get: { phoneToolsSheetPresented },
            set: { presented in
                // A resize also dismisses the sheet, but the dock now owns the panel.
                if !presented, phoneToolsSheetPresented {
                    showTool(nil)
                }
            }
        )
    }
    private var phoneSheetDetentBinding: Binding<PresentationDetent> {
        Binding(
            get: { tools.panel.phoneDetent == .full ? .large : .medium },
            set: { detent in
                guard phoneToolsSheetPresented else { return }
                tools.panel.phoneDetent = detent == .large ? .full : .half
                saveSidePanelMemory()
            }
        )
    }

    private var dockedToolsTrailingInset: CGFloat {
        toolsWidth.map { $0 + Self.toolsPanelInset } ?? 0
    }

    private func boundedToolsWidth(_ width: CGFloat) -> CGFloat {
        min(max(DesignTokens.Size.sidebarMin, width.rounded()),
            paneWidth - TopicsPane.minimumConversationWidth - Self.toolsPanelInset)
    }

    private var toolsDivider: some View {
        let remembered = tools.panel.width.map { CGFloat($0) } ?? CGFloat(preferredToolsWidth)
        let start = boundedToolsWidth(remembered)
        let onMac = ProcessInfo.processInfo.isiOSAppOnMac
        let hitWidth = onMac ? DesignTokens.Space.stackSmall : DesignTokens.Size.topBarRow / 2
        let reset = {
            let def = Double(DesignTokens.Size.sidebarDefault)
            preferredToolsWidth = def
            tools.panel.width = def
            saveSidePanelMemory()
        }
        return Capsule()
            .fill(toolsDividerHovered || resizingTools != nil ? Palette.textDim : Palette.hairline)
            .frame(width: DesignTokens.Size.focusRing, height: DesignTokens.Size.topBarRow)
            .frame(width: hitWidth, alignment: .center)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .background { if !onMac { ColumnResizePointer() } }
            .onHover { toolsDividerHovered = $0 }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($resizingTools) { drag, width, _ in
                        width = boundedToolsWidth(start - drag.translation.width)
                    }
                    .onEnded { drag in
                        let finalWidth = Double(boundedToolsWidth(start - drag.translation.width))
                        preferredToolsWidth = finalWidth
                        tools.panel.width = finalWidth
                        saveSidePanelMemory()
                    }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded { reset() })
            .padding(.vertical, DesignTokens.Size.topBar)
            .offset(x: -hitWidth / 2)
            .accessibilityElement()
            .accessibilityIdentifier("chat-tools-resize")
            .accessibilityLabel("Resize chat tools")
            .accessibilityValue("\(Int(resizingTools ?? start)) points")
            .accessibilityAdjustableAction { direction in
                let finalWidth = Double(boundedToolsWidth(start + (direction == .increment ? 10 : -10)))
                preferredToolsWidth = finalWidth
                tools.panel.width = finalWidth
                saveSidePanelMemory()
            }
            .accessibilityAction { reset() }
    }
    private var toolsCoverChat: Bool { toolsVisible && toolsWidth == nil }

    private func saveSidePanelMemory() {
        SidePanelMemory.save(tools.panel, for: toolsMemoryKey)
    }

    private func toggleSidePanel() {
        if toolsVisible {
            showTool(nil)
            return
        }
        if findOpen { toggleFind() }
        replyFocused = false
        withAnimation(AppMotion.sidebar(reduceMotion: reduceMotion)) {
            tools.panel.reopenPanel()
        }
        ChatToolsMemory.store.setUserTab(tools.selection, for: toolsMemoryKey)
        saveSidePanelMemory()
    }

    private func togglePanelFullSize() {
        if canDockTools {
            withAnimation(AppMotion.sidebar(reduceMotion: reduceMotion)) {
                tools.panel.isFullSize.toggle()
            }
        } else {
            tools.panel.phoneDetent = tools.panel.phoneDetent == .full ? .half : .full
        }
        saveSidePanelMemory()
    }

    private func showTool(_ tool: ChatTool?) {
        if findOpen { toggleFind() }
        if tool != .terminal {
            terminalInputFocused = false
            sideCtrlArmed = false
        }
        if tool != nil { replyFocused = false }
        ChatToolsMemory.store.setUserTab(tool, for: toolsMemoryKey)
        // Animate only the edge crossing. A tab change, divider drag, pane switch or
        // background teardown must not start another sidebar animation.
        if (tools.panel.isOpen) != (tool != nil) {
            withAnimation(AppMotion.sidebar(reduceMotion: reduceMotion)) { tools.selection = tool }
        } else {
            tools.selection = tool
        }
        saveSidePanelMemory()
    }

    private func dismissCoveringTools() {
        terminalInputFocused = false
        sideCtrlArmed = false
        withAnimation(AppMotion.sidebar(reduceMotion: reduceMotion)) { tools.panel.closePanel() }
        saveSidePanelMemory()
    }

    private func restoreToolsIfNeeded() {
        #if DEBUG
        if let fixture = SidePanelFixture.current {
            if let only = fixture.onlyAgent, agent?.name != only { return }
            if !tools.panel.isOpen {
                fixture.apply(to: tools)
                saveSidePanelMemory()
            }
            return
        }
        #endif
        let plan = ChatToolsMemory.store.restore(
            for: toolsMemoryKey,
            canDockSideBySide: canDockTools,
            hasPreviewContent: tools.hasPreviewContent
        )
        if selectedToolTerminal != plan.selectedTerminalPaneID {
            selectedToolTerminal = plan.selectedTerminalPaneID
        }
        if let lastTab = plan.lastTab, !tools.panel.isOpen {
            tools.restoreLastSelection(lastTab)
        }
        if !tools.panel.isOpen {
            let restored = SidePanelMemory.store.restore(for: toolsMemoryKey, canDockSideBySide: canDockTools)
            if !restored.state.tabs.isEmpty || restored.state.width != nil || restored.shouldShow {
                tools.panel = restored.state
            } else if let visibleTab = plan.visibleTab {
                tools.selection = visibleTab
            }
        }
    }

    private func openChatFile(_ path: String) {
        guard !tools.refuses(path, cwd: agent?.cwd) else { return }
        if showingTopics { setMode(.chat) }
        showTool(.preview)
        tools.open(path, agent: agent, client: client)
    }

    private func openChatFileItem(_ file: ChatFile) {
        if showingTopics { setMode(.chat) }
        tools.openChatFile(file)
        saveSidePanelMemory()
    }

    private var chatFileSourceProvider: @Sendable (ChatFile) -> (any ChatFileRangeSource)? {
        let client = self.client
        let agent = self.agent
        return { _ in
            guard let agent else { return nil }
            return HerdrClientChatFileSource(client: client, agent: agent)
        }
    }
    /// Whether the per-agent prompt history sheet is currently presented from the More menu
    /// fallback (when the right toolbar is not reachable); held here so it stays mounted across
    /// transient `transcript_unsupported` refusals.
    @State private var showingPromptHistory = false

    private var findRequest: FindRequest? {
        guard findOpen else { return nil }
        return FindRequest(term: findTerm, generation: findGeneration, direction: findDirection)
    }
    /// One-time gate for the "switch Claude Code to smooth (classic) scrolling" banner.
    /// Persisted app-wide via UserDefaults, so once the reader answers it once — Switch
    /// OR dismiss, for ANY Claude Code pane — it never shows again. See `showTuiBanner`.
    @AppStorage("tui.classicPrompted") private var tuiClassicPrompted = false

    private let router = InputRouter()
    private let promptLog: PromptLogStore?

    /// `initialReply` pre-fills the reply box — used when opening a freshly-spawned
    /// agent's pane with the new-agent task ready to send. The agent is not
    /// promptable at spawn; the task is delivered automatically (as a prompt) the
    /// moment the pane reports a composer — never typed raw into the still-booting
    /// pane. A non-empty `initialReply` puts the view into the pending-delivery
    /// state.
    init(client: HerdrClient, paneID: String, title: String, agent: AgentInfo? = nil,
         initialReply: String = "", isForeground: Bool = true,
         onNavigate: @escaping (Int) -> Void = { _ in }, onClose: @escaping () -> Void = {},
         promptLog: PromptLogStore? = nil,
         onOpenTerminal: ((SessionTerminal) -> Void)? = nil,
         onOpenVoiceSettings: (() -> Void)? = nil,
         sessionTerminals: SessionTerminalsStore? = nil,
         agentGroups: AgentGroupsStore? = nil,
         toolsMachineScope: String = "",
         sidebarOwnsLeadingEdge: Bool = false,
         ordinaryHerdr: Bool = false) {
        self.client = client
        self.paneID = paneID
        self.title = title
        self.isForeground = isForeground
        self.onNavigate = onNavigate
        self.onClose = onClose
        self.promptLog = promptLog
        self.onOpenTerminal = onOpenTerminal
        self.onOpenVoiceSettings = onOpenVoiceSettings
        self.sessionTerminals = sessionTerminals
        self.agentGroups = agentGroups
        self.toolsMachineScope = toolsMachineScope
        self.sidebarOwnsLeadingEdge = sidebarOwnsLeadingEdge
        self.ordinaryHerdr = ordinaryHerdr
        _agent = State(initialValue: agent)
        _localWakePhase = State(initialValue: agent?.isHibernated == true
            ? .sleeping(sinceUnixMs: agent?.hibernatedSinceUnixMs)
            : .awake)
        _replyDraft = State(initialValue: ComposerDraftText(initialReply))
        _pendingPrefill = State(initialValue: !initialReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        _chatModelOwner = StateObject(wrappedValue: ChatModelOwner(ChatModel(target: paneID)))
        _topicsModel = StateObject(wrappedValue: TopicsModel(target: paneID))
        _mode = State(initialValue: ChatPreference.mode(paneID: paneID))
    }

    private var group: AgentGroup? { agent.map { AgentRow(info: $0).group } }
    private var wakePhase: AgentWakePhase {
        wakeStore?.phase(for: paneID, fallback: agent) ?? localWakePhase
    }
    /// The page offers the Chat view: an omp agent on a `agent_transcript` machine, or an agy,
    /// claude or codex agent on a machine that also advertises its transcript capability, unless
    /// the server's latest answer is that it cannot give this agent a transcript. A hibernated
    /// agent keeps Chat available across recoverable `transcript_unsupported` refusals so older
    /// servers degrade to the Sleeping state instead of dropping to Terminal and waking the pane.
    private var chatAvailable: Bool {
        ChatPreference.supportsChat(agent?.agent, transcriptCapable: transcriptCapable,
                                    agyCapable: transcriptAgyCapable,
                                    claudeCapable: transcriptClaudeCapable,
                                    codexCapable: transcriptCodexCapable)
            && (!chatModel.unsupported || (keepsRefusedChat && chatModel.unsupportedRecoverable))
    }
    /// omp without a login may have no conversation yet; its chat is where the sign-in is.
    private var keepsRefusedChat: Bool {
        !wakePhase.isAwake || ompSetup != nil || chatModel.signIn.wasNeeded
    }
    /// The one prompt-history availability input (#1242): the history button, its popover or
    /// sheet, and the selection handler below all read this value, resolved once from Chat
    /// support and the server's refusal.
    private var promptHistoryAvailability: AgentPromptHistoryAvailability {
        .resolve(chatAvailable: chatAvailable, recoveryNeeded: chatRecoveryNeeded)
    }
    /// Whether the More menu offers a fallback "New terminal" action (for views where the right
    /// toolbar's Terminals tab is not reachable, e.g. terminal-only agents or Terminal mode).
    private var canCreateMenuTerminal: Bool {
        shownMode != .chat && (sessionTerminals?.canShare(for: agent, paneID: paneID, client: client) ?? false)
    }
    /// A chat-capable agent whose transcript was refused. A just-started agent can be refused
    /// for its first seconds, until its session file or conversation DB is ready (#604); the
    /// page keeps asking so Chat appears without restarting the app.
    private var chatRecoveryNeeded: Bool {
        ChatPreference.needsRecovery(agent?.agent, transcriptCapable: transcriptCapable,
                                     agyCapable: transcriptAgyCapable,
                                     claudeCapable: transcriptClaudeCapable,
                                     codexCapable: transcriptCodexCapable,
                                     unsupported: chatModel.unsupportedRecoverable)
    }
    /// Gaps between transcript retries while Chat is refused, in seconds. The last one repeats.
    private static let chatRecoveryDelays: [UInt64] = ChatPreference.recoveryDelays
    /// The page offers Topics: an omp agent on a machine with `agent_topics` that answered its
    /// topic list this session, or whose session file already holds topics. Everything else
    /// keeps exactly today's `Chat | Terminal` page.
    private var topicsAvailable: Bool {
        topicsCapable && ChatPreference.isOmp(agent?.agent)
            && (topicsModel.offered || agent?.topicSessions?.contains { !$0.topicID.isEmpty } == true)
    }
    /// What the page shows: the switch position, where the agent offers it.
    private var shownMode: ChatPreference.Mode {
        ChatPreference.resolved(mode, chatAvailable: chatAvailable, topicsAvailable: topicsAvailable)
    }
    /// The page's own chat is on screen: Chat, or Topics with the Inbox selected, which stays
    /// beside the topics column (iPad) or under the topics panel (iPhone) like any topic's chat.
    private var showingChat: Bool { shownMode == .chat || inboxBesideTopics }
    private var showingTopics: Bool { shownMode == .topics }
    /// Topics with no topic open, on an agent whose own conversation shows: the Inbox is the
    /// open conversation (owner, 2026-12-06).
    private var inboxBesideTopics: Bool {
        shownMode == .topics && chatAvailable && topicsModel.topic(topicsModel.selectedTopicID) == nil
    }
    /// A topic's chat is open; it brings its own composer.
    private var showingTopicChat: Bool { showingTopics && !inboxBesideTopics }
    /// The topic whose chat is actually mounted on screen, or nil when Topics is not showing
    /// or no listed topic is open.
    private var visibleTopicChatID: String? {
        ReplyListenPolicy.visibleTopicID(
            showingTopics: showingTopicChat,
            resolvedTopicID: topicsModel.topic(topicsModel.selectedTopicID)?.id
        )
    }
    /// How Topics lays out: as a column beside the conversation (`.regular`) only where the pane
    /// fits both. A regular size class says nothing about the width the Agents sidebar leaves (a
    /// 744 pt iPad with it open leaves 336 pt). Narrower, Topics lays out as on iPhone: a panel over
    /// the Inbox and a topic as its own screen. Unmeasured (0), the size class decides.
    private var topicsSizeClass: UserInterfaceSizeClass {
        guard paneSizeClass == .regular else { return .compact }
        let fits = paneWidth == 0 || paneWidth >= TopicsPane.columnWidth + 1 + TopicsPane.minimumConversationWidth
        return fits ? .regular : .compact
    }
    /// iPhone, Topics over the Inbox: the panel and its scrim reach down over the composer slot
    /// (its proposals bar sits there), so the page's composer is not drawn under them.
    private var topicsPanelOverInbox: Bool { inboxBesideTopics && topicsSizeClass != .regular }
    /// iPad, Topics with the column open: the Inbox and its composer start right of the column.
    private var topicsColumnInset: CGFloat {
        topicsSizeClass == .regular && showingTopics && !topicsModel.columnHidden ? TopicsPane.columnWidth + 1 : 0
    }
    private var paneCoveredBySheet: Bool {
        chatCovered || chatCoveredAbove || showingPromptHistory || showReplyAttachSheet || toolsCoverChat
    }
    /// The owner sees this pane's chat: it is shown, the pane is in front, the app is active
    /// and nothing presented covers it, so prompt history reads the replies it shows
    /// (`PromptLogStore.chatShown`).
    private var chatSeen: Bool {
        PromptLogChatVisibility.seen(showingChat: showingChat, inFront: isForeground,
                                     appActive: scenePhase == .active,
                                     // The iPhone topics panel is opaque over the Inbox: none of
                                     // its replies is seen under it.
                                     covered: paneCoveredBySheet || topicsPanelOverInbox)
    }
    /// iPhone, a topic open: the topic is its own screen ("Topics · A, revised"), with its own
    /// "‹ Topics" header, so the page's header and switch step aside. The terminal is not
    /// mounted under Topics, so this changes no terminal size.
    private var topicFullScreen: Bool {
        topicsSizeClass == .compact && showingTopics && topicsModel.topic(topicsModel.selectedTopicID) != nil
    }
    /// Chat or Topics covers the page instead of the terminal.
    private var coversTerminal: Bool { shownMode != .terminal }
    /// The terminal is mounted only when it is what the page shows. Not under Chat or Topics,
    /// and not while an omp page that opens in Chat (or Topics) still waits for the capability
    /// answer, or it would start a backfill, a stream and a size claim it drops a moment later.
    private var mountsTerminal: Bool {
        if coversTerminal { return false }
        let mayOpenCovered = mode != .terminal && ChatPreference.maySupportChat(agent?.agent)
        return capabilitiesResolved || !mayOpenCovered
    }

    private func setMode(_ value: ChatPreference.Mode) {
        if findOpen { toggleFind() }
        mode = value
        ChatPreference.remember(paneID: paneID, mode: value)
        if value != .terminal {
            terminalInputFocused = false
        }
        if value == .topics {
            replyFocused = false
        }
    }

    /// The switch. Topics brings the topics column (iPad) or panel (iPhone) in over the open
    /// conversation, which stays: from Chat that is the Inbox. Topics again puts it away.
    private func selectMode(_ value: ChatPreference.Mode) {
        withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) {
            guard value == .topics else {
                setMode(value)
                return
            }
            if showingTopics {
                if inboxBesideTopics && (topicsSizeClass == .compact || !topicsModel.columnHidden) {
                    setMode(.chat)
                } else if topicsSizeClass == .regular {
                    topicsModel.columnHidden.toggle()
                }
                return
            }
            if showingChat { topicsModel.selectedTopicID = nil }
            topicsModel.columnHidden = false
            setMode(.topics)
        }
    }

    /// "Inbox" in Topics: on iPad with the column open, the Inbox becomes the open conversation
    /// beside it; otherwise the column or panel goes away and the page shows Chat.
    private func openInboxFromTopics() {
        withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) {
            if topicsSizeClass == .regular && !topicsModel.columnHidden && chatAvailable {
                topicsModel.selectedTopicID = nil
            } else {
                setMode(.chat)
            }
        }
    }
    /// The pane header label: the agent's NAME first (matching the list), then the model (kind) and
    /// the cwd folder as context — each appended only when it adds information. E.g.
    /// "herdr-app · claude · herdr-ios"; a name equal to its kind or folder collapses to just the name.
    private var heading: String {
        let name = agent?.displayName ?? title
        var parts: [String] = []
        if !name.isEmpty { parts.append(name) }                       // never a leading " · " for an empty name
        if let kind = agent?.agent, !kind.isEmpty, !parts.contains(kind) { parts.append(kind) }
        if let cwd = agent?.cwd {
            let folder = URL(fileURLWithPath: cwd).lastPathComponent
            // Dedup the folder against BOTH name and kind, and drop the non-folders URL yields for a
            // root/empty cwd ("/" and "." respectively).
            if !folder.isEmpty, folder != "/", folder != ".", !parts.contains(folder) { parts.append(folder) }
        }
        return parts.isEmpty ? title : parts.joined(separator: " · ")   // fall back so the header is never blank
    }
    // Send is withheld only while the auto-delivery loop is actively polling (it
    // owns delivery then). A pending pre-fill does NOT disable the button once the
    // loop stops — instead the button ROUTES a pre-fill through the prompt-only
    // path (see the replyBar action), so it can never fall to rawKeys send_text.
    private var hasReplyContent: Bool {
        !replyAttachments.isEmpty || !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var canSend: Bool {
        hasReplyContent && !sending && !replyDictating && !loadingReplyAttachment
    }

    /// Whether to offer the one-time "switch to smooth (classic) scrolling" banner:
    /// ONLY for Claude Code panes (agent kind contains "claude") and only until the reader
    /// has answered it once (`tuiClassicPrompted`). Deliberately gates on agent KIND + the
    /// one-shot flag, not on probing the alt-screen/mouse state — simpler, and correct
    /// even after the switch since the flag suppresses any re-show. codex/gemini/plain
    /// shells never see it.
    private var showTuiBanner: Bool {
        // Never render during a buildbox screenshot or an XCUITest run. The banner takes its own
        // ~150pt of flow space above the terminal, which would push the scroll receipts' hard-coded
        // dy:0.35 drag origin off the scroll view — their scroll/ccscroll mocks seat a claude-kind
        // pane — reproducing the exact movedDiff~0 dead-scroll failure those receipts exist to catch.
        // ScreenshotMock is #if DEBUG-only and this view builds in ALL configs, so the guard is
        // DEBUG-gated (a bare reference breaks the Release/Distribution archive; release has no mock
        // harness, so nothing to suppress there). Same guard shape AppDelegate uses for push/prompts.
        #if DEBUG
        if ScreenshotMock.mode != nil { return false }
        #endif
        // contains("claude") to stay consistent with DesignSystem's agent-kind colour/glyph mapping,
        // so a claude-family kind is classified uniformly everywhere. Only shown in Terminal mode.
        guard shownMode == .terminal else { return false }
        return (agent?.agent?.contains("claude") ?? false) && !tuiClassicPrompted
    }

    /// The UI text-size setting. Read in `body` only to observe it, so the pane
    /// CHROME (header/keycaps, which use Typography) re-renders at the new
    /// Typography.scale even while kept mounted. Terminal CONTENT is insulated —
    /// it uses its own `terminal.fontSize`, unaffected by this.
    @AppStorage("ui.fontScale") private var uiFontScale: Double = 1.0

    // Mutually exclusive hosts: only a visible terminal owns a stream and PTY size.
    private var liveTerminal: some View {
        LiveTerminalView(client: client, paneID: paneID,
                         onNavigate: onNavigate, isForeground: isForeground,
                         // Releases the width claim while the scene is in the
                         // background; cleared with the remount decision below.
                         sceneBackgrounded: wasBackgrounded,
                         // The find and reply fields own their own responders.
                         // Terminal focus is never inferred from device idiom.
                         wantsTerminalKeyFocus: isForeground && !replyFocused && !findFocused
                             && terminalInputFocused,
                         // Set by the collapse chevron so the resign in updateUIView can
                         // tell a deliberate dismissal from an incidental body pass.
                         collapseToken: terminalCollapseToken,
                         onTerminalFocusRequest: {
                             replyFocused = false
                             terminalInputFocused = true
                         },
                         jumpToTailToken: jumpToTailToken,
                         onTailStateChange: { terminalAtTail = $0 },
                         onHistoryPagingChange: { terminalHistoryPaging = $0 },
                         loadEarlierHistoryToken: loadEarlierHistoryToken,
                         // The host's current belief, so a `streamGen` remount seeds a
                         // fresh Coordinator instead of replaying the last jump.
                         isAtTail: terminalAtTail,
                         fontSize: CGFloat(terminalFontSize),
                         predictiveEcho: predictiveEcho,
                         // Read on foreground to tell a suspended stream from a
                         // still-running one; see the scenePhase handler below.
                         liveness: terminalLiveness,
                         inputBox: terminalInput,
                         controlArmed: showingChat ? $sideCtrlArmed : $ctrlArmed,
                         userInputToken: userInputToken,
                         findRequest: showingChat ? nil : findRequest,
                         onFindResult: { index, total in
                             if !showingChat { findMatches = (index, total, false) }
                         },
                         // A file dropped anywhere on the terminal joins the reply,
                         // exactly as one dropped on the composer bar does (#575).
                         fileDrop: TerminalFileDrop(
                             onTargetChange: { terminalDropTargeted = $0 },
                             onDrop: { acceptDroppedFiles($0) }))
            // Reconnect on refresh: a new id re-creates the view → fresh stream/connection.
            .id(streamGen)
            .accessibilityIdentifier("terminal-surface")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // A small horizontal inset so the grid gets a clean, symmetric
            // margin instead of the last column hugging the right edge.
            .padding(.horizontal, 8)
            // The composer's drop highlight, around the whole terminal while a
            // file drag hovers it. An overlay that never hit-tests, so the drop
            // still lands on the terminal surface underneath.
            .overlay {
                if terminalDropTargeted {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Palette.brand, lineWidth: 2)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("terminal-drop-highlight")
                }
            }
            // NOTE: do NOT attach a SwiftUI .onTapGesture here. A tap gesture on
            // this UIViewRepresentable competes with the wrapped UIScrollView's
            // native pan and starves terminal scroll drags. LiveTerminalView's
            // UIKit recognizer owns the explicit direct-input tap instead.
            // A visible, one-finger replacement for the double tap that used to
            // jump to the tail (given back to SwiftTerm, which needs it for word
            // select). An OVERLAY, not a gesture, for the reason stated above:
            // only the button itself hit-tests, taps elsewhere reach the terminal.
            .overlay(alignment: .bottom) {
                ZStack {
                    if !terminalAtTail {
                        JumpToLatestButton(label: "Jump to latest output", identifier: "terminal-jump-latest",
                                           regularGlass: true) { jumpToTailToken += 1 }
                            .padding(.bottom, 16)
                            .transition(AppMotion.floatingPillTransition(reduceMotion: reduceMotion))
                    }
                }
                .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: terminalAtTail)
            }
            // An overlay for the same reason: only the offer capsule hit-tests, and
            // the loading one lets touches through to the terminal.
            .overlay(alignment: .top) {
                ZStack {
                    TerminalHistoryCapsule(state: terminalHistoryPaging) { loadEarlierHistoryToken += 1 }
                }
                .animation(AppMotion.fade(reduceMotion: reduceMotion), value: terminalHistoryPaging)
            }
    }

    // `page` and `body` are one modifier chain in two properties: as a single expression it is
    // too long for the compiler to type-check.
    private var page: some View {
        let _ = HangWatch.trace("page", id: paneID, [
            "front": isForeground, "agent": agent?.agentStatus, "draft": reply, "sending": sending,
            "replyFocus": replyFocused, "termFocus": terminalInputFocused, "findFocus": findFocused,
            "keyboard": composerKeyboard.isVisible, "termHeight": terminalHeight, "header": headerInset,
            "chrome": bottomChromeHeight, "note": chatNoteHeight, "block": bottomBlockHeight,
            "width": paneWidth, "covered": chatCovered, "coveredAbove": chatCoveredAbove,
            "atTail": terminalAtTail, "find": findOpen, "tool": tools.selection])
        #if DEBUG
        let _ = RosterRenderCounts.recordPane()
        #endif
        // Observe the text-size setting so the pane chrome re-renders at the new scale.
        let _ = uiFontScale
        return ZStack(alignment: .top) {
            // The terminal is its own ground — one shade under the app (groundMachine
            // #0B0D1C vs ground #13162A). Per the design, the output IS the ground and
            // the chrome floats over it; this is that base shade.
            Palette.groundMachine.ignoresSafeArea()
            VStack(spacing: 0) {
                // The live terminal: a real SwiftTerm VT fed by the pane.stream raw
                // byte firehose (#40), full-bleed as the machine ground. A terminal
                // tap enables direct PTY input; the reply bar remains the deliberate
                // prompt path for agent messages.
                Group {
                    if mountsTerminal {
                        liveTerminal
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { terminalHeight = $0 }
                            .padding(.top, topInset)
                    } else {
                        // Chat, Topics, or an omp page still learning whether it can show them:
                        // no terminal underneath. Its backfill, stream and size claim used to load
                        // ahead of the transcript on the same link (Chat's first page on 3G:
                        // 2.95 s with the terminal under it, 1.67 s without). Switching to the
                        // terminal mounts it then.
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { terminalHeight = $0 }
                            .padding(.top, topInset)
                    }
                }
                .overlay {
                    // Only the front pane's chat is mounted, and none in the background
                    // (`ScenePhase.mountsChat`): a kept-alive pane keeps its ChatModel, so
                    // fronting it again draws its newest window at once, but not hours of
                    // drawn rows that every relayout (a rotation, the background
                    // snapshots) would have to lay out again.
                    if showingChat, isForeground, scenePhase.mountsChat {
                        ChatView(client: client, model: chatModel, viewer: .owner, eventsPaneID: paneID,
                                 isActive: isForeground, live: true, agentStatus: agent?.agentStatus,
                                 wakePhase: wakePhase, onWake: wakeSleepingAgent,
                                 agentKind: agent?.agent,
                                 agentName: agent?.name,
                                 ground: Palette.groundMachine,
                                 onOpenTerminal: { setMode(.terminal) },
                                 findRequest: findRequest,
                                 onFindResult: { index, total, capped in findMatches = (index, total, capped) },
                                 onOpenTopic: { topicID in
                                     Task {
                                         if await topicsModel.openStarted(topicID: topicID, client: client) {
                                             setMode(.topics)
                                         }
                                     }
                                 },
                                 reportsSeenReplies: promptLog != nil,
                                 topInset: topInset, onOpenFile: openChatFile, onSignIn: handleSignIn)
                        // A composer keystroke redraws this page; the chat skips it
                        // (`ChatView ==`), so typing never re-evaluates the transcript.
                        .equatable()
                        .overlay {
                            ChatCommandsOutsideTap(model: chatModel.commands, draft: replyDraft, offered: offersCommands)
                        }
                        // The rows the composer grew over are not on screen (prompt history's
                        // read once seen). Through the environment: the chat itself does not redraw.
                        .environment(\.chatComposerCover, composerCover)
                        .environment(\.openChatFile, openChatFileItem)
                        .environment(\.chatFileSourceProvider, chatFileSourceProvider)
                        .environment(\.chatFileWorkingDirectory, agent?.workingDirectory)
                        .modifier(FileRefusalAlert(tools: tools))
                        .padding(.leading, topicsColumnInset)
                        .movesAtOnce(value: topicsColumnInset, reduceMotion: reduceMotion)
                        .onAppear {
                            topicsModel.connect(inboxChat: chatModel)
                            // A started topic that ended before its first turn (`start_failed`,
                            // or gone from a list): back to the Inbox, where its suggestion
                            // shows open again.
                            topicsModel.onStartFailed = { _ in
                                if mode == .topics { setMode(.chat) }
                            }
                        }
                    }
                }
                // A topic brings its own composer (a topic's chat sends to that topic only), so
                // its chat covers the page's composer slot too: drawn down over the bottom block,
                // whose composer is not drawn then (see below). With the Inbox open, only the
                // topics column (iPad) or panel (iPhone) draws here, beside or over the page's
                // own chat and composer.
                .overlay(alignment: .topLeading) {
                    if showingTopics, isForeground, scenePhase.mountsChat {
                        TopicsPane(client: client, model: topicsModel, viewer: .owner, eventsPaneID: paneID,
                                   isActive: isForeground, live: true,
                                   isHardwareCovered: paneCoveredBySheet,
                                   inboxPreview: agent?.activityText,
                                   showsInbox: inboxBesideTopics,
                                   onOpenInbox: { openInboxFromTopics() },
                                   onOpenTerminal: { setMode(.terminal) },
                                   onToggleColumn: { selectMode(.topics) },
                                   onOpenVoiceSettings: onOpenVoiceSettings)
                            // The layout the page chose (`topicsSizeClass`): a column only where it fits.
                            .environment(\.horizontalSizeClass, topicsSizeClass)
                            .padding(.top, topInset)
                            .padding(.bottom, -(totalBottomChromeHeight + ComposerStyle.restingHeight
                                + Self.replyBarTopPadding + Self.replyBarBottomPadding))
                            // In from the leading edge over the Inbox; a topic's own page fades.
                            .transition(inboxBesideTopics && !reduceMotion && AppMotion.allowed
                                ? .move(edge: .leading).combined(with: .opacity)
                                : AppMotion.opacityTransition)
                    }
                }
                // THE COMPOSER FLOATS OVER THE TERMINAL. Only its resting row (plus the
                // note and the quick keys above it) takes layout height. Every extra line,
                // the toolbar, attachments, the drag handle and the editor draw upward
                // over the terminal's bottom rows instead of taking them away. Each of
                // those used to change the terminal's size, which sent set_pty_size, made
                // the agent redraw its whole screen and froze the terminal behind a
                // snapshot for up to a second: the "reload" felt while only typing (#301).
                Color.clear
                    .frame(height: bottomSlotHeight)
                    .overlay(alignment: .bottom) {
                        // Keep the terminal's slot but unmount the UIKit text view under a
                        // topic or full-width panel: even hidden, it can take the panel's
                        // touches and accessibility hit-test.
                        if !showingTopicChat && !topicsPanelOverInbox && !toolsCoverChat {
                        VStack(spacing: 0) {
                            VStack(spacing: 0) {
                                // Chat hides the key row and places notices below the composer (Notice N3).
                                if !showingChat {
                                    if let note = actionNote {
                                        Text(note).font(Typography.app(12)).foregroundStyle(Palette.textDim)
                                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 4)
                                            .transition(AppMotion.opacityTransition)
                                            // Identified so a failing receipt can quote the refusal instead of
                                            // reporting only that nothing happened.
                                            .accessibilityIdentifier("terminal-action-note")
                                    }
                                    controlBar
                                }
                            }
                            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: actionNote)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomChromeHeight = $0 }
                            VStack(spacing: 0) { setupCardView }
                                .conversationColumn(showingChat)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { setupCardHeight = $0 }
                            // The terminal's height no longer depends on the composer, so it
                            // is a stable measure of the room the composer grows over.
                            ComposerDraftScope {
                                ChatListenComposerSwap(
                                    enabled: showingChat,
                                    cardInsets: EdgeInsets(top: Self.replyBarTopPadding, leading: 12,
                                                           bottom: Self.replyBarBottomPadding, trailing: 12),
                                    onShow: { replyFocused = false },
                                    onOpenVoiceSettings: onOpenVoiceSettings
                                ) {
                                    replyBar
                                }
                            }
                                .environment(\.composerEditorRoom, terminalHeight)
                                // In Chat on iPad and Mac, the composer takes the conversation
                                // column's width, centred under it; the terminal keeps the full width.
                                .conversationColumn(showingChat)
                            VStack(spacing: 0) {
                                if showingChat, let note = actionNote {
                                    chatActionNoteView(note)
                                }
                            }
                            .conversationColumn(showingChat)
                            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: actionNote)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chatNoteHeight = $0 }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            bottomBlockHeight = height
                            // In the measuring callback itself, not a later update: rows
                            // sampled under the old cover stop counting at once.
                            chatModel.setComposerCover(Double(Self.chatCover(block: height, slot: bottomSlotHeight)))
                        }
                        // Opaque, so rows the composer grows over do not show through the
                        // gaps between the keycaps and around the card.
                        .background(Palette.groundMachine)
                        .padding(.leading, topicsColumnInset)
                        .movesAtOnce(value: topicsColumnInset, reduceMotion: reduceMotion)
                        }
                    }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
            .padding(.trailing, dockedToolsTrailingInset)
            // Keep the chat mounted, but show only the pane ground through the full-size
            // panel's margins. A phone sheet still needs the chat behind it.
            .opacity(canDockTools && toolsCoverChat ? 0 : 1)
            .allowsHitTesting(!toolsCoverChat)
            .accessibilityHidden(toolsCoverChat)
            .overlay {
                // Keep the slide inside this pane, including on Duo. Wide/iPad layouts dock
                // side-by-side (or expand full size); narrow/iPhone layouts present a sheet.
                ZStack(alignment: .trailing) {
                    if toolsVisible, canDockTools, scenePhase.mountsChat {
                        let docked = toolsWidth != nil
                        chatToolsPanel
                            .frame(width: toolsWidth)
                            .overlay(alignment: .leading) {
                                if docked { toolsDivider }
                            }
                            .padding(docked
                                ? EdgeInsets(top: DesignTokens.Space.stackTight, leading: 0,
                                             bottom: Self.toolsPanelInset, trailing: Self.toolsPanelInset)
                                : EdgeInsets(top: DesignTokens.Space.stackTight, leading: Self.toolsPanelInset,
                                             bottom: Self.toolsPanelInset, trailing: Self.toolsPanelInset))
                            .ignoresSafeArea(.container, edges: .bottom)
                            .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .clipped()
            }
            .sheet(isPresented: phoneToolsSheetBinding) {
                chatToolsPanel
                    .presentationDetents([.medium, .large], selection: phoneSheetDetentBinding)
                    .presentationDragIndicator(.visible)
                    .presentationBackground(Palette.ground)
                    .presentationCornerRadius(DesignTokens.Radius.group)
            }
            // THE HEADER FLOATS OVER THE CONTENT, as on desktop (owner, 2026-12-06): no band,
            // the chat scrolls on up under its glass controls over a fade of the ground. A
            // sibling layer above the content, as Gram's floating header (`GramFloatingHeader`).
            // When the tools panel is docked, the header stays inside the chat column so
            // page title, mode switch, and action buttons never overlap the floating panel.
            // At full width the panel has its own header. The chat buttons would
            // otherwise sit above Exit full size and Close and take their taps.
            if !topicFullScreen && !(canDockTools && toolsCoverChat) {
                floatingHeader
                    .padding(.trailing, dockedToolsTrailingInset)
                    .zIndex(1)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            let wasDockable = canDockTools
            paneWidth = width
            if wasDockable != canDockTools, toolsVisible {
                tools.transferSearchFocus()
            }
        }
        .onChange(of: toolsCoverChat) { _, covered in
            if covered { replyFocused = false }
        }
        .onChange(of: shownMode, initial: true) { _, mode in
            if mode != .chat {
                tools.selection = nil
                sideCtrlArmed = false
            } else {
                restoreToolsIfNeeded()
            }
        }
        .onChange(of: isForeground, initial: true) { _, foreground in
            if foreground {
                if shownMode == .chat {
                    restoreToolsIfNeeded()
                }
            } else {
                sideCtrlArmed = false
                if !canDockTools {
                    tools.selection = nil
                }
            }
        }
        .onChange(of: canDockTools) { _, dockable in
            if dockable, isForeground, shownMode == .chat {
                restoreToolsIfNeeded()
            }
        }
        // Find searches the open conversation: a topic chosen from the list (which sets the
        // selection directly, not through `setMode`) closes the Inbox's search, whose toggle the
        // topic's header does not show.
        .onChange(of: topicsModel.selectedTopicID) { _, selected in
            if selected != nil, findOpen { toggleFind() }
        }
        // Left-edge swipe → back to the agents list. Edge-only, so it never fights the
        // terminal scroll. Rendered ONLY for the front pane and ONLY when the overlay sidebar
        // does not own the leading edge: EdgeSwipeBack attaches its recognizer to the WINDOW,
        // so N keep-mounted panes would otherwise stack N recognizers that all fire on one
        // edge swipe, and an overlay pull strip would otherwise also close the open agent.
        .overlay { if isForeground && !sidebarOwnsLeadingEdge { EdgeSwipeBack { onClose() } } }
    }

    var body: some View {
        page
        // The chat's sheets hang on the page, not on the chat: it unmounts in the background
        // (`ScenePhase.mountsChat`) and an open note or question must still be open on return.
        .chatSheets(client: client, model: chatModel, viewer: .owner, presents: showingChat && isForeground,
                    onOpenTerminal: { setMode(.terminal) })
        // Kept-alive panes behind the front one, Gram or Settings hold their status dot still,
        // and so does the front one while the scene is inactive, like the roster's rings.
        .environment(\.statusMotion, isForeground && scenePhase == .active)
        #if DEBUG
        .onChange(of: shownMode, initial: true) { _, value in
            if value == .chat, isForeground, ScreenshotMock.mode == .chatView,
               UITestConfig.environment["HERDR_CHAT_TOOLS_SHOT"] == "1" {
                openChatFile(ChatUXSmoke.document)
            }
        }
        // The control harness's "reply-dictation" fills the reply through this binding,
        // exactly as `MicButton` does with partial results.
        .onReceive(NotificationCenter.default.publisher(for: TerminalInteractionHarness.replyTextNotification)) { note in
            guard ScreenshotMock.mode == .control, let text = note.object as? String else { return }
            reply = text
        }
        // The harness's drop highlight switch, for a screenshot of the terminal drop target.
        .onReceive(NotificationCenter.default.publisher(for: TerminalInteractionHarness.dropHighlightNotification)) { note in
            guard ScreenshotMock.mode == .control, let on = note.object as? Bool else { return }
            terminalDropTargeted = on
        }
        #endif
        // Hardware-keyboard shortcuts for this pane. Foreground only: N keep-mounted panes
        // would otherwise register N identical Command-F bindings, and UIKit would pick one
        // arbitrarily — quite possibly a hidden pane's.
        .background { if isForeground { paneKeyboardShortcuts } }
        // Runs ONCE per slot lifetime now (the pane stays mounted, so paneID never changes):
        // the one-shot prefill delivery + first status resolve.
        .task(id: paneID) {
            // The page opens with the agent the home list already holds, so the first
            // resolve takes a list sent in the last few seconds (the home's, or one in
            // flight) instead of fetching the whole list again.
            await refresh(listSentAfter: .now - .seconds(5))
            await deliverPrefillIfNeeded()
        }
        .task(id: paneID) {
            // A chat page kept from the last launch says this server serves transcripts: the
            // Chat opens on it while the capability answer is out (slow-network fix 4). That
            // answer still decides; a failed one leaves the kept page up rather than hiding it.
            if client.contentCache?.hasTranscript(target: paneID) == true {
                transcriptCapable = true
                if ChatPreference.isAgy(agent?.agent) { transcriptAgyCapable = true }
                if ChatPreference.isClaude(agent?.agent) { transcriptClaudeCapable = true }
                if ChatPreference.isCodex(agent?.agent) { transcriptCodexCapable = true }
            }
            // Usually no request: the home screen already learned the capabilities.
            // A failed answer leaves both as they are (a kept chat page stays up).
            do {
                let capabilities = try await client.knownCapabilities()
                transcriptCapable = capabilities?.agentTranscript ?? false
                transcriptAgyCapable = capabilities?.transcriptAgy ?? false
                transcriptClaudeCapable = capabilities?.transcriptClaude ?? false
                transcriptCodexCapable = capabilities?.transcriptCodex ?? false
                topicsCapable = capabilities?.agentTopics ?? false
                commandsCapable = capabilities?.agentCommands ?? false
            } catch {}
            capabilitiesResolved = true
        }
        // Whether this omp agent offers topics (#758), on `TopicsDiscoveryBackoff`'s schedule
        // (`topics_unsupported` stops; `topics_unreachable` backs off 60 s to 10 min). The task
        // restarts, so the schedule starts over, when the pane comes to the front, the agent's
        // status changes, or its session's topic files change (`topic_sessions`, a new or
        // switched session); an `agent.topics.changed` for this pane restarts it too.
        // `TopicsFollow` keeps the list current after that.
        .task(id: [topicsCapable ? "topics" : "", ChatPreference.isOmp(agent?.agent) ? "omp" : "",
                   isForeground ? "front" : "", agent?.agentStatus ?? "",
                   (agent?.topicSessions ?? []).map(\.topicID).joined(separator: ",")]) {
            guard topicsCapable, ChatPreference.isOmp(agent?.agent), isForeground,
                  !topicsModel.offered else { return }
            await topicsModel.discover(client: client, eventsPaneID: paneID)
        }
        .modifier(TopicsFollow(client: client, model: topicsModel, eventsPaneID: paneID,
                               showsInboxChat: showingChat && isForeground && scenePhase.mountsChat,
                               showsTopics: showingTopics && isForeground && scenePhase.mountsChat))
        // The session file's topics fill the list until the agent's first list answers, so a
        // busy or slow agent never leaves Topics with only the Inbox.
        .onChange(of: wakePhase.isAwake) { wasAwake, isAwake in
            if !wasAwake && isAwake {
                Task {
                    await refresh()
                    await chatModel.refresh(client: client)
                }
            }
        }
        .onChange(of: agent?.topicSessions ?? [], initial: true) { _, sessions in
            topicsModel.seed(sessions: sessions)
        }
        // While the server refuses this omp agent a transcript, ask again: soon after it
        // starts, then less often, and at once when its status changes (its first turn writes
        // the session). Front only; a success clears `unsupported`, which ends the loop.
        .task(id: [chatRecoveryNeeded ? "retry" : "", isForeground ? "front" : "", agent?.agentStatus ?? ""]) {
            guard chatRecoveryNeeded, isForeground else { return }
            await chatModel.refresh(client: client)
            var attempt = 0
            while chatModel.unsupportedRecoverable, !Task.isCancelled {
                let delays = Self.chatRecoveryDelays
                let seconds = delays[min(attempt, delays.count - 1)]
                attempt += 1
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                guard !Task.isCancelled else { return }
                await chatModel.refresh(client: client)
            }
        }
        // Re-resolve status each time the pane returns to the front; drop either
        // keyboard owner when it backgrounds so a hidden keep-mounted pane cannot
        // retain the software keyboard. Leaving the pane stops its attachments' uploads
        // (a send already waiting on one keeps it); coming back picks them up again.
        .modifier(signInTasks)
        .onChange(of: chatModel.matchedOutgoingIDs) { _, matched in
            if let id = actionNoteOutgoingID, matched.contains(id) {
                setActionNote(nil)
            }
        }
        .onChange(of: chatModel.outgoing) { _, _ in
            if actionNoteLeftInComposer,
               !chatModel.canRecoverUnsubmitted(actionNoteOutgoingID) {
                setActionNote(nil)
            }
        }
        .onChange(of: paneAgentStore?.agent(for: paneID), initial: true) { _, live in
            if let live { adoptLiveAgent(live) }
        }
        .onChange(of: chatModel.askSettledRevision) { _, _ in
            Task { await refresh() }
        }
        .onChange(of: isForeground, initial: true) { _, nowFront in composerKeyboard.tracking = nowFront }
        .onChange(of: isForeground) { _, nowFront in
            if nowFront {
                replyUploader.resume()
                Task { await refresh() }
            } else {
                replyUploader.pause()
                ctrlArmed = false
                replyFocused = false
                terminalInputFocused = false
                ReplyListener.shared.handleChatHidden()
            }
        }
        .onChange(of: showingChat) { _, nowShowingChat in
            if isForeground && !nowShowingChat {
                ReplyListener.shared.handleChatHidden()
            }
        }
        // Leaving, switching, or losing the open topic stops a hidden Listen without relying on
        // `TopicChat.onDisappear`, which also fires on backgrounding (#1404).
        .onChange(of: visibleTopicChatID) { old, next in
            if isForeground, ReplyListenPolicy.shouldStopWhenVisibleTopicChanges(from: old, to: next) {
                ReplyListener.shared.handleChatHidden()
            }
        }
        .onDisappear {
            ctrlArmed = false
            for task in promptVerifyTasks.values { task.cancel() }
            promptVerifyTasks.removeAll()
            promptLog?.chatHidden(paneID: paneID)
            if isForeground {
                ReplyListener.shared.handleChatHidden()
            }
        }
        .onAppear { syncSeenChat() }
        .onChange(of: chatSeen) { _, _ in syncSeenChat() }
        // The slot can change under a block of the same height (its chrome).
        .onChange(of: composerCover) { _, cover in chatModel.setComposerCover(Double(cover)) }
        .onPreferenceChange(ChatCoveredKey.self) { chatCovered = $0 }
        // When the app returns to the foreground, reseed the FRONT pane the same way the
        // header refresh button does (bump streamGen → remount → a fresh keyframe, which
        // carries the scrollback on current servers; startBackfill()'s read is the fallback
        // for servers without keyframe history) — BUT ONLY IF THE STREAM ACTUALLY STOPPED.
        //
        // #62's fix keyed the reseed on scene phase alone, which is a PROXY, and the proxy
        // is only true on iOS. There the app is suspended, the stream really did stall, and
        // output produced while away is lost until a manual refresh, so a reseed repairs a
        // genuine gap. On a Mac the process keeps running while another Space or app is
        // front: frames keep arriving, nothing is lost, and the reseed then destroys a
        // perfectly live terminal — remounting throws away the reader's SELECTION and
        // scroll position, which is the whole point of the selection work in #203/#215.
        //
        // So judge the FACT instead. `terminalLiveness` records when a frame last arrived,
        // and the server pings every 20s, so a still-connected stream is at most ~20s stale
        // while `streamStuckTimeout` (50s, 2.5× the ping) is the Coordinator's own
        // definition of a dead stream. Reusing that one constant keeps the host and the
        // watchdog from drifting apart on what "dead" means.
        //
        // Gated on isForeground so only the visible pane pays a reseed; hidden keep-mounted
        // panes reseed when next front.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                ctrlArmed = false
                sideCtrlArmed = false
            }
            switch phase {
            case .background:
                wasBackgrounded = true
            case .active:
                // WHY THE PLATFORM CHECK IS HERE AND STALENESS IS NOT ENOUGH ALONE, found by
                // review. On iOS the process is SUSPENDED, so `lastFrameAt` freezes at the
                // instant of suspension and never advances while away. Return within 50s and
                // staleness reads false — yet the gap is real, because a suspended socket
                // received nothing. A daemon that windows history into its keyframes repairs
                // that gap on the in-place reconnect; an older one does not (its reconnect
                // repaints only the visible screen, the backfill runs only from `attach`), so
                // a mid-session reconnect against it leaves the scrolled-off output missing.
                // That would narrow #62's repair to backgrounds longer than 50s.
                //
                // So the two platforms are asked different questions, because their facts
                // differ. On iOS a real background IS a real gap — always reseed, exactly as
                // before this change. Only on a Mac, where the process keeps running and
                // frames keep arriving, is staleness the honest test.
                //
                // Note this is NOT the "two-line platform gate" rejected while designing
                // this: that version used the platform alone to SUPPRESS the reseed, which
                // would also have suppressed a legitimate one under App Nap. Here the
                // platform WIDENS (iOS always reseeds) and staleness still governs the Mac,
                // so an App-Nap-suspended Mac window reads stale and reseeds correctly.
                let streamDied = !ProcessInfo.processInfo.isiOSAppOnMac
                    || terminalLiveness.isStale(
                        timeout: LiveTerminalView.streamStuckTimeout
                    )
                if wasBackgrounded && isForeground && streamDied { streamGen += 1 }
                wasBackgrounded = false
            default:
                break
            }
        }
        // "open <agent>" / "tell <agent>": taken once, by the page already on screen when it
        // fronts or by the page mounting for it.
        .onAppear { takeVoiceHandoff() }
        .onReceive(VoiceCommandCenter.shared.paneHandoff) { id in
            if id == paneID { takeVoiceHandoff() }
        }
        // This pane's reports are read above; the home's `panesCovered` takes only its own.
        .transformPreference(ChatCoveredKey.self) { $0 = false }
    }

    // MARK: header

    private var chatToolsPanel: some View {
        ChatToolsPanel(tools: tools, model: chatModel, client: client, agent: agent,
                       paneID: paneID, hostID: toolsMachineScope,
                       isDocked: toolsWidth != nil,
                       isFullSize: canDockTools ? tools.panel.isFullSize : tools.panel.phoneDetent == .full,
                       isPlaybackAllowed: toolsVisible && isForeground && !replyDictating,
                       onToggleFullSize: togglePanelFullSize,
                       onSaveMemory: saveSidePanelMemory,
                       onSendComment: { text, attachments in
            guard !sending, !autoDelivering, !loadingReplyAttachment, !replyDictating else { return false }
            if toolsCoverChat { dismissCoveringTools() }
            var stagedFiles: [ComposerAttachment] = []
            for att in attachments {
                if let staged = GramStaging.stageData(att.pngData, named: att.name, in: ComposerStaging.session, maxBytes: ComposerStaging.maxFileBytes) {
                    stagedFiles.append(ComposerAttachment(name: att.name, mime: "image/png", isImage: true, staged: staged))
                }
            }
            if !stagedFiles.isEmpty {
                let remaining = max(0, ComposerStaging.maxAttachments - replyAttachments.count)
                let accepted = Array(stagedFiles.prefix(remaining))
                replyAttachments.append(contentsOf: accepted)
                startReplyUploads(accepted)
            }
            reply = reply.isEmpty ? text : reply + "\n\n" + text
            replyFocused = true
            return true
        },
                       select: showTool,
                       jump: { id in
            guard promptHistoryAvailability.permitsSelection else { return }
            if toolsCoverChat { dismissCoveringTools() }
            if findOpen { toggleFind() }
            chatModel.requestPromptJump(turnID: id)
        }, reuse: { text in
            if toolsCoverChat { dismissCoveringTools() }
            reply = reply.isEmpty ? text : reply + "\n" + text
            replyFocused = true
        }) {
            ChatToolTerminals(
                selected: $selectedToolTerminal,
                memoryKey: toolsMemoryKey,
                client: client,
                sessionTerminals: sessionTerminals,
                agentGroups: agentGroups,
                agentPaneID: paneID,
                agent: agent,
                isForeground: isForeground,
                wasBackgrounded: wasBackgrounded,
                wantsTerminalKeyFocus: isForeground && !replyFocused && !findFocused && terminalInputFocused,
                collapseToken: terminalCollapseToken,
                fontSize: CGFloat(terminalFontSize),
                predictiveEcho: predictiveEcho,
                agentInputBusy: sending || pendingPrefill,
                ctrlArmed: $sideCtrlArmed,
                onTerminalFocusRequest: {
                    replyFocused = false
                    terminalInputFocused = true
                },
                onSwitchTerminal: {
                    sideCtrlArmed = false
                    terminalInputFocused = false
                    terminalCollapseToken += 1
                },
                onAgentJumpToLatest: {
                    jumpToTailToken += 1
                },
                onAgentKey: { action, onOutcome in
                    send(action, forSideTerminal: true, onKeyOutcome: onOutcome)
                }) {
                    liveTerminal
                }
        }
    }

    /// The floating header's height while it shows; 0 under a full-screen topic, which hides it.
    private var topInset: CGFloat { topicFullScreen ? 0 : headerInset }

    /// The header, the Chat | Terminal switch and the Claude Code banner, floating over the
    /// content as on desktop (owner, 2026-12-06). The controls are glass; behind them a fade of
    /// the ground (82 % → 46 % → clear, running 22 pt below), and solid ground above them over
    /// the status bar, so rows scrolled up there never show under the clock. Its height is the
    /// chat's top margin and the terminal's top padding: a constant in every state but the
    /// banner, so the terminal keeps its size as before (a height change resizes the PTY).
    private var floatingHeader: some View {
        VStack(spacing: 0) {
            header
            // omp agents on a machine with `agent_transcript`: the Chat | Terminal switch
            // (#481), with Topics first where the agent offers them. An agent with topics
            // whose own transcript is refused still gets Topics | Terminal (#760). Other
            // agents and older servers keep exactly today's page.
            if chatAvailable || topicsAvailable {
                HStack(spacing: DesignTokens.Space.stackMedium) {
                    ChatTerminalSwitch(mode: Binding(get: { shownMode }, set: { selectMode($0) }),
                                       showsTopics: topicsAvailable, showsChat: chatAvailable)
                    if shownMode == .chat {
                        Button { toggleSidePanel() } label: {
                            Image(systemName: "sidebar.right")
                                .font(.system(size: DesignTokens.Size.icon, weight: .medium))
                                .foregroundStyle(toolsVisible ? Palette.brand : Palette.text)
                                .frame(width: DesignTokens.Size.topBarRow, height: DesignTokens.Size.control)
                                .gramGlass(Capsule())
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PaneHeaderCirclePressStyle())
                        .accessibilityLabel(toolsVisible ? "Hide chat tools" : "Show chat tools")
                        .accessibilityIdentifier("chat-tools-toggle")
                        .accessibilityHidden(!isForeground)
                    }
                }
                .padding(.top, 2).padding(.bottom, 10)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(!isForeground)
            }
            // A one-time, dismissible offer to move Claude Code off its laggy fullscreen
            // renderer onto the smooth inline "classic" one. Under the header and above the
            // terminal, inside the header's height, so it never covers output or fights the
            // header/edge-back gestures; Claude Code panes only, shown at most once.
            VStack(spacing: 0) {
                if showTuiBanner {
                    tuiBanner
                        .transition(AppMotion.searchBarTransition(reduceMotion: reduceMotion))
                }
            }
            .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: showTuiBanner)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if abs(height - headerInset) > 0.5 { headerInset = height }
        }
        #if DEBUG
        // UI tests: the find steps this header issued, so a failure tells a tap that never
        // reached Next from a step the chat did not apply.
        .overlay(alignment: .topLeading) {
            Color.clear.frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityIdentifier("find-step-probe")
                .accessibilityLabel("\(findGeneration)")
        }
        // UI tests: the header's foot, where the chat's rows start showing (`ChatView.topInset`).
        .overlay(alignment: .bottomLeading) {
            Color.clear.frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityIdentifier("pane-header-edge")
        }
        #endif
        .background {
            PaneHeaderFade(ground: Palette.groundMachine)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .background(alignment: .top) {
            GeometryReader { geometry in
                let band = max(0, geometry.frame(in: .global).minY)
                Palette.groundMachine
                    .frame(width: geometry.size.width, height: band)
                    .offset(y: -band)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .accessibilitySortPriority(1)
    }

    /// One bar (#358): back, the title block (heading over status · live time), and one
    /// capsule holding Find, Reconnect and the ⋯ actions. The bar's height is constant in
    /// every state (44 pt at 100 % text, scaled with the app text size up to 62 pt), so opening
    /// find, a pane with no agent status, or a status change can never resize the terminal
    /// underneath (a height change resizes the PTY and reflows the buffer).
    private var header: some View {
        HStack(spacing: 10) {
            PaneHeaderBackButton { onClose() }
            if findOpen {
                findField
                    .transition(AppMotion.opacityTransition)
            } else {
                titleBlock
                    .transition(AppMotion.opacityTransition)
                // The guest-share chip is taller than the status line, so it sits beside the
                // title block (vertically centred) rather than inside the fixed-height bar's
                // second line.
                if let chip = guestShare.chipText {
                    GuestShareChip(text: chip)
                        .transition(AppMotion.opacityTransition)
                }
            }
            PaneHeaderCapsule {
                // Find searches the terminal or the Chat (the Inbox beside Topics too); a topic's
                // chat and the Topics list have their own search.
                if !showingTopicChat {
                    InlineSearchToggle(isOpen: findOpen, identifier: "terminal-find",
                                       target: CGSize(width: 40, height: 44)) { toggleFind() }
                }
                if let promptLog {
                    PanePromptLogButton(store: promptLog, client: client)
                }
                PaneHeaderRefreshButton(identifier: "terminal-refresh",
                                        refreshing: (showingChat && chatModel.manualRefreshing)
                                            || (showingTopics && topicsModel.manualRefreshing)) {
                    refreshActivePane()
                }
                // Per-agent actions (⋯), only for an agent pane — as before, where they lived
                // on the status row that exists only when the pane has a status group.
                if group != nil { agentActionsMenu }
            }
        }
        .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: findOpen)
        // Fixed across find / status / no-status states, but scaled with the app's text
        // size: at 140 % the title (16 pt) over the status line (11 pt) needs ~47 pt and
        // would overflow a plain 44 pt bar. The height then changes only when the user
        // changes Settings → Text size, a deliberate one-off, never while working.
        .frame(height: max(44, (44 * Typography.scale).rounded()))
        // A keep-mounted BACKGROUND pane still renders its header, so without this every
        // loaded pane publishes its own "terminal-refresh"/"terminal-find"/"terminal-actions"
        // to the accessibility tree. VoiceOver could then land on a hidden pane's controls,
        // and an automation query for one button legitimately matches several.
        .accessibilityHidden(!isForeground)
        .padding(.horizontal, 16).padding(.top, 6)
        // Off the glass where nothing sits above the pane (iPhone Duo's side status bar).
        .topEdgeClearance(base: 6, rowHeight: 44)
        .padding(.bottom, 8)
        // No background: the header floats (see `floatingHeader`).
        .modifier(GuestSharePresenter(model: guestShare, client: client, agent: agent,
                                      fallbackTitle: title, isForeground: isForeground))
    }

    /// The heading, with the agent's status underneath (owner picks 2026-11-24, items 5 and 6, Apple
    /// clean): the status in sentence case and dim text, the activity spinner while working, the amber
    /// dot only while it needs you, no mark otherwise; then the live time in that status.
    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(heading).font(Typography.app(16, .semibold))
                .foregroundStyle(Palette.text).lineLimit(1)
            if !wakePhase.isAwake {
                HStack(spacing: 6) {
                    switch wakePhase {
                    case .sleeping(let since):
                        StatusDot(.idle)
                        Text(AgentHibernation.headerLabel(sinceUnixMs: since))
                            .font(Typography.app(13))
                            .foregroundStyle(Palette.textDim)
                            .accessibilityIdentifier("pane-status-sleeping")
                    case .waking:
                        ActivitySpinner()
                        Text("Waking…")
                            .font(Typography.app(13))
                            .foregroundStyle(Palette.textDim)
                            .accessibilityIdentifier("pane-status-waking")
                    case .wakeFailed:
                        StatusDot(.died)
                        Text("Wake failed")
                            .font(Typography.app(13))
                            .foregroundStyle(Palette.textDim)
                            .accessibilityIdentifier("pane-status-wake-failed")
                    case .awake:
                        EmptyView()
                    }
                }
                .lineLimit(1)
            } else if let group {
                HStack(spacing: 6) {
                    switch group {
                    case .working: ActivitySpinner()
                    case .needsYou: StatusDot(.waiting)
                    case .idle, .stopped, .unrecognised: EmptyView()
                    }
                    Text(group.sentenceLabel).font(Typography.app(13))
                        .foregroundStyle(Palette.textDim)
                    if let sinceMs = statusSinceMs {
                        let start = Date(timeIntervalSince1970: Double(sinceMs) / 1000)
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            Text(elapsedLabel(ctx.date.timeIntervalSince(start)))
                                .font(Typography.app(13)).monospacedDigit()
                                .foregroundStyle(Palette.textFaint)
                        }
                    }
                }
                .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// When the agent entered its current status — the SAME anchor the list card's
    /// time-in-state badge uses (`status_since_unix_ms`, daemon #173), so the two
    /// screens cannot disagree about one fact.
    ///
    /// This used to read `lastCompletedTurn.completedUnixMs` and call it an
    /// approximation of the current turn's start. For an IDLE agent that happens to be
    /// exact — it went idle precisely when its last turn completed — which is why idle
    /// always matched and the bug hid. For a WORKING agent it is the moment the
    /// PREVIOUS turn finished, so the header over-counted by the entire idle gap before
    /// the current turn began. The real field existed all along; the header was never
    /// repointed at it when the list badge was.
    ///
    /// The completed-turn value stays as the fallback for a daemon too old to report
    /// `status_since` — a slightly-off timer beats no timer.
    private var statusSinceMs: Int64? {
        statusAnchorUnixMs(statusSinceUnixMs: agent?.statusSinceUnixMs,
                           lastCompletedUnixMs: agent?.lastCompletedTurn?.completedUnixMs)
    }

    /// Compact elapsed-time label: "45s", "1m 20s", "12m", "1h 5m". Seconds show only
    /// for the first ten minutes, where they read as motion; past that the minute (then
    /// hour) is enough.
    private func elapsedLabel(_ interval: TimeInterval) -> String {
        let total = Int(max(0, interval))
        let s = total % 60, m = (total / 60) % 60, h = total / 3600
        if h > 0 { return "\(h)h \(m)m" }
        if m >= 10 { return "\(m)m" }
        if m > 0 { return "\(m)m \(s)s" }
        return "\(s)s"
    }

    /// The header's ⋯ overflow — the per-agent mute today, and the home for future
    /// per-agent actions. When muted, the button shows a struck bell so the state reads
    /// at a glance without opening the menu.
    private var agentActionsMenu: some View {
        StableActionsMenu(title: "More actions", identifier: "terminal-actions",
                          items: { agentActionsMenuItems() }) { pressed in
            PaneActionsMenuLabel(notificationsOff: mute.isMuted(paneID), pressed: pressed)
        }
        .sheet(isPresented: $editingAvatar) {
            if let agent {
                AgentAvatarSheet(agent: agent, name: title,
                                 badge: group.map(AgentAvatarBadge.init) ?? .none,
                                 badgeLabel: group?.label ?? "")
            }
        }
        .sheet(isPresented: $showingPromptHistory) {
            AgentPromptHistorySheet(
                chatModel: chatModel,
                client: client,
                agentTitle: agent?.displayName ?? title,
                availability: promptHistoryAvailability,
                onSelect: { turnID in
                    showingPromptHistory = false
                    guard promptHistoryAvailability.permitsSelection else { return }
                    if findOpen { toggleFind() }
                    if toolsCoverChat { dismissCoveringTools() }
                    if !showingChat || topicsPanelOverInbox { setMode(.chat) }
                    chatModel.requestPromptJump(turnID: turnID)
                },
                onClose: { showingPromptHistory = false }
            )
            .presentationDetents([.medium, .large])
        }
        .coversChat(editingAvatar)
    }

    /// The ⋯ menu's entries, asked for each time it opens.
    private func agentActionsMenuItems() -> [UIMenuElement] {
        var items: [UIMenuElement] = [
            PaneActionsMenuItems.copySection(client: client, paneID: paneID),
            PaneActionsMenuItems.textSizeSection(
                increaseID: "terminal-font-increase", decreaseID: "terminal-font-decrease",
                onIncrease: {
                    if coversTerminal { chatFontSize = ChatTextSize.stepped(chatFontSize, by: 1) }
                    else { terminalFontSize = min(terminalFontSize + 1, 24) }
                },
                onDecrease: {
                    if coversTerminal { chatFontSize = ChatTextSize.stepped(chatFontSize, by: -1) }
                    else { terminalFontSize = max(terminalFontSize - 1, 9) }
                },
                onReset: {
                    if coversTerminal { chatFontSize = ChatTextSize.defaultPoints }
                    else { terminalFontSize = 12.5 }
                }),
        ]
        if coversTerminal {
            items += PaneActionsMenuItems.chatEntries(showDetails: $showDetails,
                                                      foldAgentMessages: $foldAgentMessages)
        }
        if promptHistoryAvailability.offersMenuFallback(
            rightToolbarReachable: shownMode == .chat,
            showingTopicChat: showingTopicChat
        ) {
            items.append(UIAction.entry("Agent prompt history", systemImage: "clock.arrow.circlepath",
                                        identifier: "terminal-agent-prompts") { showingPromptHistory = true })
        }
        if canCreateMenuTerminal {
            items.append(UIAction.entry("New terminal", systemImage: "terminal", identifier: "terminal-new-shell",
                                        attributes: creatingMenuTerminal ? .disabled : []) {
                guard !creatingMenuTerminal, let sessionTerminals else { return }
                creatingMenuTerminal = true
                Task {
                    defer { creatingMenuTerminal = false }
                    do {
                        let terminal = try await sessionTerminals.createTerminal(
                            client: client, cwd: agent?.cwd, focus: true
                        )
                        onOpenTerminal?(terminal)
                    } catch {
                        setActionNote("couldn't open a terminal: \(error)")
                    }
                }
            })
        }
        if agent != nil, !ordinaryHerdr {
            items.append(UIAction.entry("Share with someone", systemImage: "person.badge.plus",
                                        identifier: "terminal-share") { guestShare.isSharing = true })
        }
        if agent != nil, avatars?.canEdit == true {
            items.append(UIAction.entry("Avatar…", systemImage: "person.crop.circle",
                                        identifier: "agent-avatar-edit") { editingAvatar = true })
        }
        if !ordinaryHerdr {
            let muted = mute.isMuted(paneID)
            items.append(UIAction.entry(muted ? "Unmute notifications" : "Mute notifications",
                                        systemImage: muted ? "bell" : "bell.slash") { mute.toggle(paneID) })
        }
        items.append(UIAction.entry("Close agent", systemImage: "xmark.circle", attributes: .destructive) {
            Task {
                try? await client.closePane(paneID: paneID)
                onClose()   // the pane is gone → back to the agents list
            }
        })
        return items
    }

    /// Tells prompt history whether the owner sees this pane's chat (`chatSeen`).
    private func syncSeenChat() {
        guard let promptLog else { return }
        if chatSeen {
            promptLog.chatShown(paneID: paneID, model: chatModel, client: client)
        } else {
            promptLog.chatHidden(paneID: paneID)
        }
    }

    private func refreshActivePane() {
        if showingTopics {
            // The list, and the open conversation: a topic's, or the Inbox beside the list.
            Task { await topicsModel.manualRefresh(client: client) }
            if inboxBesideTopics {
                Task { await chatModel.manualRefresh(client: client) }
            }
        } else if showingChat {
            Task { await chatModel.manualRefresh(client: client) }
        } else {
            streamGen += 1
            Task { await refresh() }
        }
    }

    /// Hardware-keyboard shortcuts for this pane, carried by hidden zero-size buttons —
    /// the same pattern the split view uses for Command-K and Command-slash
    /// (`keyboardShortcuts`, :1931-1947).
    ///
    /// Why not `UIKeyCommand` on the terminal view, where the Ctrl chords live? Because
    /// Ctrl chords have to be TAKEN BACK from macOS's emacs-style text bindings, which is
    /// what `wantsPriorityOverSystemBehavior` is for (LiveTerminalView.swift:436-447).
    /// Command chords have no such competitor: the vendored terminal declares no
    /// `keyCommands`, and its `pressesBegan` has no branch for a Command-modified letter,
    /// so the press walks up the responder chain to these buttons untouched.
    @ViewBuilder private var paneKeyboardShortcuts: some View {
        Button("Find in terminal") {
            if findOpen { findFocused = true } else { toggleFind() }
        }
        .keyboardShortcut("f", modifiers: .command)
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)

        Button("Refresh active view") { refreshActivePane() }
        .keyboardShortcut("r", modifiers: .command)
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)

        // Escape closes the find bar, matching every other find bar. Only bound while the
        // bar is open, so it cannot swallow an Escape the terminal wants — vi users press
        // it constantly, and stealing it would be a far worse bug than missing shortcut.
        if findOpen {
            Button("Close search") { toggleFind() }
                .keyboardShortcut(.escape, modifiers: [])
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
    }

    /// The inline find field, shared with Gram's header (`InlineSearchField`).
    ///
    /// Replaces the heading rather than adding a header row: growing the header would
    /// resize the terminal mid-search and reflow the buffer under the reader, moving the
    /// very match they are looking at.
    private var findField: some View {
        InlineSearchField(
            placeholder: "Find",
            text: $findTerm,
            focus: $findFocused,
            matches: (index: findMatches.0, total: findMatches.1, capped: findMatches.2),
            onNext: { stepFind(.forward) },
            onPrevious: { stepFind(.backward) },
            identifierPrefix: "terminal-find"
        )
    }

    /// Opens the find bar and takes focus, or closes it and hands focus back.
    ///
    /// Closing clears the term, which is what drops the highlight (`findRequest` goes nil).
    /// It deliberately does NOT jump to the tail: a reader who searched into history is
    /// still reading history.
    private func toggleFind() {
        if toolsCoverChat {
            dismissCoveringTools()
        }
        if findOpen {
            withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                findOpen = false
                findTerm = ""
                findMatches = (0, 0, false)
            }
            findFocused = false
        } else {
            withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                findOpen = true
            }
            findFocused = true
            // An armed one-shot Ctrl would otherwise encode the next keystroke as a control
            // byte — including one typed into the find field.
            ctrlArmed = false
        }
    }

    /// One next/previous step. The generation bump is what tells the Coordinator this is a
    /// step rather than an edit of the term.
    private func stepFind(_ direction: FindRequest.Direction) {
        guard !findTerm.isEmpty else { return }
        findDirection = direction
        findGeneration += 1
    }

    // MARK: classic-renderer banner

    /// The one-time offer to switch Claude Code from its laggy fullscreen renderer to the
    /// smooth inline "classic" one. A compact `surface` card with a hairline border (the
    /// kit's card shell), reusing the existing tokens: Geist app voice, ink text tiers, and
    /// the same ink-fill primary button as the send/keycap controls. Purely additive — it
    /// touches neither the scroll code, the PTY width-lock, nor the pane lifecycle.
    private var tuiBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.textDim)
                Text("Smoother scrolling for Claude Code")
                    .font(Typography.app(14, .semibold)).foregroundStyle(Palette.text)
                Spacer(minLength: 8)
                Button { dismissTuiBanner() } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.textFaint).frame(width: 28, height: 28)
                }
                .accessibilityLabel(Text("Dismiss"))
            }
            Text("Switch Claude Code to smooth scrolling? Revert with /tui fullscreen.")
                .font(Typography.app(12)).foregroundStyle(Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button { switchToClassicTui() } label: {
                    Text("Switch").font(Typography.app(13, .semibold)).foregroundStyle(Palette.ground)
                        .padding(.horizontal, 18).padding(.vertical, 8)
                        .background(Palette.text).clipShape(Capsule())
                }
                .disabled(switchingTui)
                .opacity(switchingTui ? 0.5 : 1)
                Button { dismissTuiBanner() } label: {
                    Text("Not now").font(Typography.app(13, .semibold)).foregroundStyle(Palette.textDim)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(Palette.surfaceRaised).clipShape(Capsule())
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Palette.surface).clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.hairline, lineWidth: 1))
        .padding(.horizontal, 12).padding(.top, 10)
    }

    /// [Switch] sends `/tui default` with `waitUntil: anyAgentStatus`. A confirmed
    /// delivery closes the banner; an uncertain result also closes it rather than
    /// inviting a duplicate send. Genuine non-delivery keeps the retry available.
    /// Claude Code persists the slash command in ~/.claude/settings.json, so one
    /// successful switch also changes future agents on that host.
    private func switchToClassicTui() {
        // Coalesce repeated taps: without this each tap would queue another /tui default prompt
        // (the reply box's send is already gated by `sending`; the banner had no equivalent).
        guard !switchingTui else { return }
        switchingTui = true
        promptSendEpoch += 1
        let pane = paneID
        // A confirmed send dismisses the banner. An uncertain result also dismisses
        // it: leaving a one-tap retry after the PTY may have received /tui default
        // would queue a duplicate. The note directs the reader to the terminal.
        Task {
            defer { switchingTui = false }
            do {
                _ = try await client.prompt(pane: pane, text: "/tui default",
                                            waitUntil: HerdrClient.anyAgentStatus, timeoutMs: 6000)
                withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) {
                    tuiClassicPrompted = true
                }
                setActionNote("Switched to smooth scrolling.")
            } catch let error as APIError {
                if PromptRejection(error).mayHaveReachedAgent {
                    withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) {
                        tuiClassicPrompted = true
                    }
                    setActionNote(Self.promptRejectionNote(for: error, inChat: showingChat))
                } else {
                    setActionNote("Couldn't switch. Tap Switch to try again")
                }
            } catch {
                setActionNote("Couldn't switch. Tap Switch to try again")
            }
        }
    }

    /// [Not now] / ✕ — asked once, for ALL agents: set the one-time flag so the banner
    /// never nags again (persisted app-wide via @AppStorage).
    private func dismissTuiBanner() {
        withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) {
            tuiClassicPrompted = true
        }
    }

    // MARK: input

    // No Approve/Reject buttons: a fixed "1"/"2" mapping assumes a two-option
    // menu shape the server never guarantees, and both reviewers found it could
    // submit the OPPOSITE of the label (a menu with a broader grant at 2). Until
    // the option list is delivered as structured data, the reader answers by
    // typing the choice and pressing Return — which is the safe, verifiable path.
    // The keycap row is HORIZONTALLY SCROLLABLE so it can hold more than fits the
    // phone's width (esc/arrows/tab plus Shift+Tab, Ctrl, ^C, Return) without
    // collapsing each cap. Caps are intrinsic width (not maxWidth:.infinity, which
    // would expand infinitely inside a horizontal scroll view).
    //
    // #359: related keys share one group shape, a Space key follows esc, and Return is
    // PINNED outside the scroll view so it is always one tap away on iPhone.
    private var controlBar: some View {
        TerminalKeyRow(
            ctrlArmed: $ctrlArmed,
            isInputEnabled: !(sending || pendingPrefill),
            onKey: { send(.key($0)) },
            onRawSequence: { send(.rawSequence($0)) },
            onJumpToLatest: { jumpToTailToken += 1 }
        )
    }
    @ViewBuilder
    private var replyAttachmentStrip: some View {
        if !replyAttachments.isEmpty || loadingReplyAttachment {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(replyAttachments) { attachment in
                        replyAttachmentChip(attachment)
                            .transition(AppMotion.chipTransition(reduceMotion: reduceMotion))
                    }
                    if loadingReplyAttachment {
                        HStack(spacing: 8) {
                            Spinner()
                            Text("Adding attachment…").font(Typography.app(12))
                        }
                        .foregroundStyle(Palette.textDim)
                        .padding(12)
                        .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 15))
                        .transition(AppMotion.chipTransition(reduceMotion: reduceMotion))
                        .accessibilityIdentifier("terminal-attachment-loading")
                    }
                }
                .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: replyAttachments.map(\.id))
                .animation(AppMotion.fade(reduceMotion: reduceMotion), value: loadingReplyAttachment)
                .padding(.horizontal, 7)
            }
            .fixedSize(horizontal: false, vertical: true)
            .transition(AppMotion.opacityTransition)
        }
    }

    private func replyAttachmentChip(_ attachment: ComposerAttachment) -> some View {
        ComposerAttachmentChip(
            name: attachment.name, size: attachment.size, isImage: attachment.isImage,
            previewURL: attachment.staged?.url,
            state: .for(attachment, upload: replyUploader.phase(of: attachment.id), sending: sending,
                        sendingID: replySendingAttachmentID, failedID: replyFailedAttachmentID),
            // A file still uploading can go: removing it cancels its upload. Only a send
            // in flight holds the strip, so the batch it is delivering stays whole.
            canRemove: !sending,
            onRemove: { removeReplyAttachment(attachment) },
            onRetry: { replyUploader.retry(attachment.id) }
        )
        .accessibilityIdentifier("terminal-attachment")
    }


    private var replyBar: some View {
        AdaptiveComposer(
            text: reply,
            isFocused: replyFocused,
            hasAccessory: !replyAttachments.isEmpty || loadingReplyAttachment,
            showsLeading: composerKeyboard.isVisible && !findFocused && (replyFocused || terminalInputFocused),
            isRecording: replyDictating,
            onCommands: offersCommands && reply.isEmpty ? { openCommands() } : nil
        ) { editorHeight in
            ComposerTextField(
                text: Bindable(replyDraft).text,
                // Dictation owns the field; an upload must not resign its first responder.
                isEnabled: !replyDictating,
                isFocused: replyFocused,
                onFocusChange: { focused in
                    replyFocused = focused
                    if focused { terminalInputFocused = false }
                },
                isPresented: isForeground,
                onChange: { oldValue, newValue in
                    handleReplyChange(old: oldValue, new: newValue)
                },
                onReturn: { currentText in
                    guard !sending, !replyDictating,
                          !replyAttachments.isEmpty
                            || !currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { return }
                    if takeCommand(currentText) { return }
                    ctrlArmed = false
                    sendTapped(currentText)
                },
                onPasteFile: pasteReplyAttachment,
                fixedHeight: editorHeight,
                listKeys: commandKeys
            )
            .frame(minWidth: 0, maxWidth: .infinity)
        } accessory: {
            replyAttachmentStrip
        } leading: {
            Button {
                terminalCollapseToken += 1
                ctrlArmed = false
                replyFocused = false
                terminalInputFocused = false
            } label: {
                ComposerActionIcon(image: Image("ComposerKeyboard"))
            }
            .buttonStyle(ComposerIconButtonStyle())
            .accessibilityLabel("Collapse keyboard")
        } actions: {
            HStack(spacing: 4) {
                ComposerAttachButton(busy: loadingReplyAttachment) { openReplyAttachSheet() }
                    .disabled(sending || autoDelivering || loadingReplyAttachment)
                    .accessibilityIdentifier("terminal-attach-button")
                MicButton(text: Bindable(replyDraft).text,
                          isActive: isForeground && !autoDelivering,
                          isHardwareCovered: paneCoveredBySheet || topicsPanelOverInbox,
                          recording: $replyDictating,
                          context: VoiceContext(activeAgent: agent?.name ?? title),
                          onStart: { ctrlArmed = false },
                          onVoiceSubmit: { text in
                              // The Send button's own gates; "press enter" is that button.
                              guard !sending, !autoDelivering, !loadingReplyAttachment, !replyDictating else { return }
                              sendTapped(text)
                          })
                    .fixedSize()
                    .disabled(sending || autoDelivering)
                // One slot for Send and Saved Prompts, so the Send press survives the swap
                // the clearing composer makes in the same frame.
                ZStack {
                    if !hasReplyContent {
                        SavedPromptsMenu(onSelect: usePrompt)
                            .disabled(sending || autoDelivering || replyDictating)
                            .transition(AppMotion.iconSwapTransition(reduceMotion: reduceMotion))
                    } else {
                        Button {
                            // The box keeps the keyboard for a command.
                            if takeCommand(reply) { return }
                            sendTapped()
                            terminalInputFocused = false
                            // A device behaviour, not layout: only the iPhone keyboard is always
                            // docked full-width over the pane, hiding the reply just sent and the
                            // agent's answer, so Send puts it away there. iPad's can float or be
                            // hardware and stays up. Holds on both iPhone Duo displays (idiom .phone).
                            if UIDevice.current.userInterfaceIdiom == .phone {
                                terminalCollapseToken += 1
                                replyFocused = false
                            }
                        } label: {
                            ComposerActionIcon(image: Image("ComposerSend"), primary: true, busy: sending,
                                               progress: replyUploader.sendProgress(replyAttachments, sending: sending))
                        }
                        .buttonStyle(ComposerIconButtonStyle())
                        .disabled(!canSend)
                        .fixedSize()
                        .transition(AppMotion.iconSwapTransition(reduceMotion: reduceMotion))
                        .accessibilityLabel("Send reply")
                        .accessibilityIdentifier("terminal-send-button")
                    }
                }
                .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: hasReplyContent)
                .modifier(ChatSendPress(trigger: sendPresses))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12).padding(.top, Self.replyBarTopPadding).padding(.bottom, Self.replyBarBottomPadding)
        // The "/" commands float over the chat, without moving it.
        .overlay(alignment: .topLeading) { commandsDrawer }
        // DRAG AND DROP, the other half of "get a file in from a Mac or an iPad". The
        // whole bar is the target, not just the field: a dragged file is aimed at the
        // composer, and a 40-point text view is a cruel thing to hit with a trackpad.
        // `.item` covers everything a Finder or Files drag vends, and each provider goes
        // through the SAME staging path as a paste, so the cap, the type rule and the
        // named-agent guard are shared rather than re-stated.
        .onDrop(of: [.item], isTargeted: $replyDropTargeted) { providers in
            acceptDroppedFiles(providers)
        }
        // THE PAPERCLIP, the same sheet and pickers as the Gram page and the guest pane.
        // Picks land in the same chip strip and send through the same
        // `sendPromptWithAttachments` as a paste or a drop.
        .composerAttachPicker(
            isPresented: $showReplyAttachSheet, loads: replyLoads,
            room: { ComposerStaging.maxAttachments - replyAttachments.count }
        ) { outcome in
            let picked = outcome.files.map {
                ComposerAttachment(name: $0.name, mime: $0.mime, isImage: $0.isImage, staged: $0.staged)
            }
            replyAttachments += picked
            startReplyUploads(picked)
            setActionNote(outcome.note)
        }
        .overlay {
            if replyDropTargeted {
                RoundedRectangle(cornerRadius: ComposerStyle.cornerRadius, style: .continuous)
                    .strokeBorder(Palette.brand, lineWidth: 2)
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
                    .allowsHitTesting(false)
            }
        }
    }

    private func setActionNote(_ text: String?, leftInComposer: Bool = false, outgoingID: String? = nil) {
        actionNoteEpoch += 1
        actionNote = text
        actionNoteLeftInComposer = text != nil && leftInComposer
        actionNoteRecoveryClaimed = false
        actionNoteOutgoingID = text != nil ? outgoingID : nil
    }

    private func isOutgoingMatched(_ id: String?, in model: ChatModel?) -> Bool {
        guard let id, let model else { return false }
        return model.isOutgoingMatched(id)
    }

    private func isOutgoingTracked(_ id: String?, in model: ChatModel?) -> Bool {
        guard let id, let model else { return false }
        return model.outgoing.contains(where: { $0.id == id })
    }

    /// Surfaces a `leftInComposer` (`agent_prompt_unsubmitted`) notice. In Chat mode, arms
    /// the inline `Press Enter` recovery button ONLY when `outgoingID` is still an active
    /// `.unconfirmed` outbox entry in the current session (`canRecoverUnsubmitted`); otherwise
    /// (already matched/consumed, rolled over to a replacement session, or cold/failed load)
    /// directs the reader to Terminal without arming a raw `\r` write.
    private func setUnsubmittedPromptNotice(_ text: String, outgoingModel: ChatModel?, outgoingID: String?) {
        guard showingChat else {
            setActionNote(text, leftInComposer: false, outgoingID: nil)
            return
        }
        if let outgoingModel, outgoingModel.canRecoverUnsubmitted(outgoingID) {
            setActionNote(text, leftInComposer: true, outgoingID: outgoingID)
        } else {
            setActionNote("Left unsubmitted in the agent's prompt — check Terminal",
                          leftInComposer: false, outgoingID: nil)
        }
    }

    /// Surfaces an ordinary prompt delivery/rejection notice unless `outgoingID` has already
    /// been positively matched against a real user entry in the transcript (`isOutgoingMatched`).
    private func setPromptDeliveryNotice(_ text: String, outgoingModel: ChatModel?, outgoingID: String?) {
        if isOutgoingMatched(outgoingID, in: outgoingModel) {
            setActionNote(nil)
            return
        }
        let trackedID = isOutgoingTracked(outgoingID, in: outgoingModel) ? outgoingID : nil
        setActionNote(text, leftInComposer: false, outgoingID: trackedID)
    }

    private func pressEnterFromNotice() {
        guard actionNoteLeftInComposer, !actionNoteRecoveryClaimed else { return }
        actionNoteRecoveryClaimed = true
        send(.rawSequence("\r"), recoveryEpoch: actionNoteEpoch)
    }

    /// Notice N3: quiet centered caption below the Chat composer with a subtle status dot and
    /// an inline "Press Enter" button when `agent_prompt_unsubmitted` left text in the pane's
    /// composer, so the reader can submit without switching to Terminal.
    @ViewBuilder
    private func chatActionNoteView(_ note: String) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Circle()
                .fill(actionNoteLeftInComposer ? Palette.waiting : Palette.textFaint)
                .frame(width: 5, height: 5)
                .accessibilityHidden(true)
            Text(note)
                .font(Typography.app(12))
                .foregroundStyle(Palette.textDim)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("terminal-action-note")
            if actionNoteLeftInComposer {
                Button {
                    pressEnterFromNotice()
                } label: {
                    Text(actionNoteRecoveryClaimed ? "Sending…" : "Press Enter")
                        .font(Typography.app(12, .semibold))
                        .foregroundStyle(actionNoteRecoveryClaimed ? Palette.textFaint : Palette.brand)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(actionNoteRecoveryClaimed || sending)
                .accessibilityIdentifier("terminal-action-note-press-enter")
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
        .transition(AppMotion.opacityTransition)
    }
    /// Stages every DROPPED file. A drop hands over the whole selection at once and has to be
    /// asked for all of it here (`PastedFile.startStaging`); the files then land one after
    /// another, in drag order, after any paste or pick still loading (`replyLoads`).
    ///
    /// Only the FILES in a drop are staged: a text item beside them (a Finder drag also
    /// vends the path as text) is not an attachment. The composer bar and the terminal
    /// (#575) both drop through here.
    ///
    /// Returns true when at least one provider is worth staging, which is what tells
    /// SwiftUI the drop was accepted.
    private func acceptDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        let files = TerminalFileDrop.files(in: providers)
        guard !files.isEmpty else { return false }
        // A decline is either the cap or a pane that cannot take attachments; both have set
        // their note, and both apply to every file.
        guard !sending, replyTakesAttachment() else { return true }
        let room = ComposerStaging.maxAttachments - replyAttachments.count
        let loads = PastedFile.startStaging(files, room: room)
        ctrlArmed = false
        replyLoads.add {
            for (index, load) in loads.enumerated() {
                // The files past the room stage only in the place of one that failed.
                guard index < room || replyTakesAttachment() else { break }
                let staged = await load()
                finishReplyAttachmentPaste(staged.attachment)
                if let refusal = staged.refusal { setActionNote(refusal) }
            }
        }
        return true
    }

    /// Stages a pasted FILE of any kind — a photo, a PDF, a log, a zip — as the reply's
    /// attachment. Returns false when this composer cannot take it (a send in flight, a
    /// pane with no named intent agent, or an item that vends no file type), so the caller
    /// pastes normally instead of swallowing the gesture.
    ///
    /// Only IMAGES used to be accepted, which made "paste a photo" work and "paste the log
    /// you just copied" silently do nothing. The delivery path never cared: staging, the
    /// Gram upload channel and the prompt reference are all byte-agnostic, so the image
    /// restriction was in the type filter alone.
    @discardableResult
    private func pasteReplyAttachment(_ provider: NSItemProvider) -> Bool {
        guard !sending, !loadingReplyAttachment, replyTakesAttachment() else { return false }
        // Which representation to stage, and how, is `PastedFile`'s rule, shared with the
        // guest pane's terminal drop.
        guard let type = PastedFile.stagingType(of: provider) else { return false }
        ctrlArmed = false
        replyLoads.add {
            let staged = await PastedFile.stage(provider, as: type)
            finishReplyAttachmentPaste(staged.attachment)
            if let refusal = staged.refusal { setActionNote(refusal) }
        }
        return true
    }

    /// Whether the reply can take one more attachment, the gate every way in shares:
    /// under the count cap and addressed to a named agent. Uploading to Gram does not
    /// require a ready prompt; the host separately decides whether to accept the prompt.
    private func replyTakesAttachment() -> Bool {
        guard replyAttachments.count < ComposerStaging.maxAttachments else {
            setActionNote("Up to \(ComposerStaging.maxAttachments) attachments at a time.")
            return false
        }
        guard agent?.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        else {
            setActionNote("Choose a named agent to attach files.")
            return false
        }
        return true
    }

    private func openReplyAttachSheet() {
        guard !sending, !loadingReplyAttachment, replyTakesAttachment() else { return }
        ctrlArmed = false
        showReplyAttachSheet = true
    }

    private func finishReplyAttachmentPaste(_ attachment: ComposerAttachment?) {
        guard let attachment else {
            setActionNote("Couldn't add that attachment.")
            return
        }
        // `replyLoads` runs one load at a time, but a drop counts its room before an earlier
        // paste or pick has landed. This is the only place that knows the staged bytes exist.
        guard replyAttachments.count < ComposerStaging.maxAttachments else {
            if let staged = attachment.staged {
                try? FileManager.default.removeItem(at: staged.dir)
            }
            setActionNote("Up to \(ComposerStaging.maxAttachments) attachments at a time.")
            return
        }
        replyAttachments.append(attachment)
        startReplyUploads([attachment])
        setActionNote(nil)
    }

    /// Starts uploading newly staged files at once, so Send only has to post them.
    private func startReplyUploads(_ files: [ComposerAttachment]) {
        replyUploader.start(files, client: client, into: $replyAttachments)
    }

    private func removeReplyAttachment(_ attachment: ComposerAttachment) {
        guard let current = replyAttachments.first(where: { $0.id == attachment.id }) else { return }
        replyAttachments.removeAll { $0.id == attachment.id }
        // Cancels a running upload, deletes the staged bytes, and discards a finished upload.
        replyUploader.remove(current)
        // An attachment dropped AFTER its gram message posted (a batch that failed
        // halfway) must not leave that message behind in the agent's inbox.
        if let messageID = current.messageID {
            Task { try? await client.gramDelete(id: messageID) }
        }
    }



    /// Insert a saved prompt into the reply field and send it — the same path a typed reply
    /// takes (`sendTapped` → mode-aware `send(.submitText)` → confirmed `agent.prompt`).
    private func usePrompt(_ p: SavedPrompt) {
        reply = p.text
        sendTapped()
    }

    /// Routes a reader action through InputRouter, then executes the plan. A
    /// refusal is shown, never a silent no-op; a rejection surfaces a clear reason.
    /// Wakes a hibernated pane on demand (Wake / Retry button in ChatView).
    private func wakeSleepingAgent() {
        let since = wakePhase.sinceUnixMs ?? agent?.hibernatedSinceUnixMs
        localWakePhase = localWakePhase.beginningWake(sinceUnixMs: since)
        wakeStore?.beginWake(paneID: paneID, sinceUnixMs: since)
        Task {
            do {
                try await client.wakePane(paneID: paneID)
                await refresh()
                await chatModel.refresh(client: client)
            } catch {
                let message = (error as? APIError)?.message ?? error.localizedDescription
                localWakePhase = localWakePhase.failingWake(error: message, sinceUnixMs: since)
                wakeStore?.failWake(paneID: paneID, error: message)
            }
        }
    }

    /// `restoresUnsentText`: the text never sat in the composer (a "tell <agent> … press enter"
    /// message), so a send that definitely did not land puts it there instead of losing it.
    private func send(_ action: InputAction, recoveryEpoch: Int? = nil, restoresUnsentText: Bool = false,
                      forSideTerminal: Bool = false, onKeyOutcome: ((String?) -> Void)? = nil) {
        if case .submitText(let text) = action, !text.isEmpty, replyAttachments.isEmpty,
           showingChat, !forSideTerminal, holdsMessages {
            holdMessage(text)
            return
        }
        if case .submitText(let text) = action, !text.isEmpty, wakePhase.isSleepingOrFailed {
            let since = wakePhase.sinceUnixMs ?? agent?.hibernatedSinceUnixMs
            localWakePhase = localWakePhase.beginningWake(sinceUnixMs: since)
            wakeStore?.beginWake(paneID: paneID, sinceUnixMs: since)
        }
        if case .submitText(let text) = action, !replyAttachments.isEmpty {
            if !autoDelivering { userInputToken += 1 }
            sendPromptWithAttachments(text, attachments: replyAttachments)
            return
        }
        let mode = router.mode(for: agent, inChat: showingChat && !forSideTerminal)
        let plan = router.plan(action: action, pane: paneID, mode: mode)
        let isKeyAction: Bool
        switch plan {
        case .keys, .rawText: isKeyAction = true
        default: isKeyAction = false
        }
        // Prevent rapid double-taps, SavedPrompts, or programmatic sends from racing inside
        // the daemon's delivery window while still allowing rapid keycaps to queue in order.
        if !isKeyAction {
            guard !sending else { return }
        }
        // EVERY EXPLICIT HOST-SIDE INPUT cancels a retained resize frame, not just the
        // control-bar caps: this funnel also carries the reply submit, the saved-prompt
        // send and the raw sequences. The automatic pre-fill delivery is excluded on
        // purpose — nobody touched anything, so there is no user act to honour.
        if !autoDelivering { userInputToken += 1 }
        let outgoingModel = showingChat && !forSideTerminal && !autoDelivering ? chatModel : nil
        // Skip staging an optimistic bubble ONLY on a confirmed initial-load failure — never
        // on a valid cached open (`showCached`), which still stages immediately and waits for
        // the live snapshot (#1032).
        let canStageBubble = outgoingModel.map { !$0.initialLoadFailed } ?? false
        let outgoingID: String?
        if canStageBubble, case .submitText(let text) = action, !text.isEmpty {
            // The bubble enters (and the chat follows it) on the send motion; staged now.
            outgoingID = withAnimation(ChatSendMotion.bubble(reduceMotion: reduceMotion)) {
                outgoingModel?.stageOutgoing(text: text, author: .owner)
            }
        } else {
            outgoingID = nil
        }
        if outgoingID != nil { acceptChatSend() }
        // CLEARED NOW, NOT WHEN THE ROUND TRIP RETURNS.
        //
        // The composer is content-sized and the terminal takes whatever height is left,
        // so clearing the text RESIZES THE PTY. Doing it on the reply meant a second
        // resize hundreds of milliseconds to seconds after the keyboard had already
        // caused one: two reflows, two agent repaints and two retained frames for a
        // single send, the later one landing while the reader was still watching the
        // first settle. Clearing here folds that height change into the keyboard's own
        // sweep.
        //
        // It is still only ever THIS text: restored below if the send was refused or
        // did not land, and never over something typed since (the composer stays
        // editable for the whole round trip — see the `isEnabled` comment in replyBar).
        let clearedReply: String?
        if case .submitText(let text) = action, reply == text, !text.isEmpty {
            clearedReply = text
            // In Chat a multi-line composer shrinks with the bubble; the text clears at once.
            ChatSendMotion.clearComposer(inChat: outgoingModel != nil) { reply = "" }
        } else if restoresUnsentText, case .submitText(let text) = action, !text.isEmpty {
            clearedReply = text
        } else {
            clearedReply = nil
        }
        // An attachment batch keeps its caption until every upload and its prompt
        // have completed; its separate path above owns the late clear.
        func restoreClearedReply() {
            guard let clearedReply else { return }
            if reply.isEmpty {
                reply = clearedReply
            } else if restoresUnsentText {
                // A dictated message never overwrites what was typed; it goes after it.
                reply += " " + clearedReply
            }
        }
        // Keep rapid taps responsive, but dispatch their writes in order. A failure
        // cancels keys already queued behind it rather than silently changing a chord.
        if isKeyAction {
            let targetPane: String
            switch plan {
            case .rawText(let pane, _), .keys(let pane, _): targetPane = pane
            default: targetPane = paneID
            }
            // In Terminal mode (or the side terminal) with a mounted live pane and no
            // Chat recovery guard, enqueue synchronously onto the pane's `PaneInputSender`
            // so keycap taps and direct keyboard typing share one FIFO order.
            let canUseInputBox = ((!showingChat && mountsTerminal) || forSideTerminal)
                && recoveryEpoch == nil && terminalInput.isAvailable(for: targetPane)
            if canUseInputBox {
                let receipt: PaneInputSender.DeliveryReceipt
                switch plan {
                case .rawText(_, let text):
                    receipt = terminalInput.enqueue(text)
                case .keys(let pane, let keys):
                    if let bytes = InputRouter.plainKeyBytes(for: keys) {
                        receipt = terminalInput.enqueue(bytes)
                    } else {
                        receipt = terminalInput.enqueueBarrier {
                            try await client.sendKeys(pane: pane, keys: keys)
                        }
                    }
                default:
                    return
                }
                Task { @MainActor in
                    switch await TerminalInputBox.awaitKey(receipt) {
                    case .delivered:
                        setActionNote(nil)
                        onKeyOutcome?(nil)
                    case .ignored:
                        break
                    case .failed(let message):
                        setActionNote(message)
                        onKeyOutcome?(message)
                    }
                }
                return
            }
            keyQueue.enqueue(
                operation: {
                    if let outgoingModel, let outgoingID,
                       !(await outgoingModel.prepareOutgoing(outgoingID, client: client, requireSnapshot: false)) {
                        restoreClearedReply()
                        return
                    }
                    switch plan {
                    case .rawText(let pane, let text):
                        if let recoveryEpoch {
                            guard actionNoteEpoch == recoveryEpoch else { return }
                            guard let outgoingModel,
                                  outgoingModel.canRecoverUnsubmitted(actionNoteOutgoingID) else {
                                setActionNote(nil)
                                return
                            }
                        }
                        try await client.sendText(pane: pane, text: text)
                        outgoingModel?.updateOutgoing(outgoingID, state: .unconfirmed)
                        if recoveryEpoch == nil || actionNoteEpoch == recoveryEpoch {
                            setActionNote(nil)
                        }
                    case .keys(let pane, let keys):
                        try await client.sendKeys(pane: pane, keys: keys)
                        outgoingModel?.updateOutgoing(outgoingID, state: .unconfirmed)
                        setActionNote(nil)
                    default:
                        break
                    }
                },
                onCancelled: {
                    if let recoveryEpoch, actionNoteEpoch == recoveryEpoch {
                        // Definite pre-write cancellation: restore one-shot Press Enter claim.
                        actionNoteRecoveryClaimed = false
                    }
                    outgoingModel?.updateOutgoing(outgoingID, state: .notDelivered("An earlier key send failed."))
                },
                onSuccess: {
                    onKeyOutcome?(nil)
                    if let outgoingModel {
                        Task { await outgoingModel.refresh(client: client) }
                    }
                },
                onFailure: { error, message in
                    if let apiError = error as? APIError {
                        outgoingModel?.updateOutgoing(outgoingID, state: TranscriptSendState(rejection: apiError))
                    } else {
                        outgoingModel?.updateOutgoing(outgoingID, state: .unconfirmed)
                    }
                    if recoveryEpoch == nil || actionNoteEpoch == recoveryEpoch {
                        setActionNote(message)
                    }
                    onKeyOutcome?(message)
                    if let outgoingModel {
                        Task { await outgoingModel.refresh(client: client) }
                    }
                }
            )
            return
        }
        sending = true
        promptSendEpoch += 1
        // Key-row taps made before this send, to the same pane, land first, whether or
        // not they succeed (an Escape must not be overtaken by the prompt).
        let waitForEarlierKeys = capturePendingKeysWait()
        Task {
            await waitForEarlierKeys()
            defer { sending = false }
            if let outgoingModel, let outgoingID,
               !(await outgoingModel.prepareOutgoing(outgoingID, client: client, requireSnapshot: false)) {
                restoreClearedReply()
                return
            }
            do {
                switch plan {
                case .prompt(let pane, let text):
                    try await submitPrompt(pane: pane, text: text, outgoingModel: outgoingModel, outgoingID: outgoingID)
                case .text(let pane, let text):
                    try await client.sendText(pane: pane, text: text)
                    outgoingModel?.updateOutgoing(outgoingID, state: .unconfirmed)
                    setActionNote("Written to terminal; press Enter to run it.")
                case .refused(let reason):
                    if let recoveryEpoch, actionNoteEpoch == recoveryEpoch {
                        actionNoteRecoveryClaimed = false
                    }
                    setActionNote("not sent: \(reason)")
                    outgoingModel?.updateOutgoing(outgoingID, state: .notDelivered(reason))
                    restoreClearedReply()
                    return
                case .rawText, .keys:
                    break
                }
                // The live stream provides output; only a prompt send needs to
                // re-resolve agent status and input mode.
                await refresh()
            } catch let apiError as APIError {
                outgoingModel?.updateOutgoing(outgoingID, state: TranscriptSendState(rejection: apiError))
                if case .prompt = plan {
                    let rejection = PromptRejection(apiError)
                    if rejection == .leftInComposer {
                        setUnsubmittedPromptNotice(Self.promptRejectionNote(for: apiError, inChat: showingChat),
                                                   outgoingModel: outgoingModel, outgoingID: outgoingID)
                    } else if rejection.mayHaveReachedAgent {
                        setPromptDeliveryNotice(Self.promptRejectionNote(for: apiError, inChat: showingChat),
                                                outgoingModel: outgoingModel, outgoingID: outgoingID)
                    } else if let outgoingModel, case .submitText(let text) = action,
                              apiError.code == "agent_blocked", await freshSetup() != nil {
                        // omp lost its login before this page heard of it.
                        if let outgoingID { outgoingModel.withdrawOutgoing(outgoingID) }
                        holdMessage(text)
                    } else {
                        setActionNote(Self.promptRejectionNote(for: apiError, inChat: showingChat))
                        restoreClearedReply()
                    }
                } else {
                    setActionNote("send failed: \(apiError)")
                    restoreClearedReply()
                }
            } catch {
                outgoingModel?.updateOutgoing(outgoingID, state: .unconfirmed)
                if case .prompt = plan {
                    // A transport failure does not prove whether the server wrote
                    // bytes before losing the response. Don't invite a blind resend.
                    setPromptDeliveryNotice("couldn't confirm delivery — check the terminal before sending again",
                                            outgoingModel: outgoingModel, outgoingID: outgoingID)
                } else {
                    setActionNote("send failed: \(error)")
                    restoreClearedReply()
                }
            }
            // The request returned: look for the prompt in the transcript now, not at the
            // next agent event or poll. Off this task, so the composer is not held for it.
            if let outgoingModel {
                Task { await outgoingModel.refresh(client: client) }
            }
        }
    }
    /// Posts every staged attachment (`GramAttachmentSender`), then submits ONE prompt
    /// naming them all. Each file has been uploading since it was added (`replyUploader`),
    /// so Send posts the uploaded ones at once and waits on any still uploading.
    ///
    /// A file that already uploaded or already posted is skipped on a retry: the sender
    /// writes each attachment's `uploadID` / `messageID` back into `replyAttachments` as
    /// soon as it is known, so tapping Send again after a mid-batch failure re-sends only
    /// what did not land.
    private func sendPromptWithAttachments(_ text: String, attachments: [ComposerAttachment]) {
        // The destination is captured BEFORE the first await: `agent` is re-resolved on
        // every refresh, and a batch can span minutes.
        guard !sending else { return }
        guard let target = agent?.name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty
        else {
            setActionNote("Choose a named agent to attach files.")
            return
        }

        let outgoingModel = showingChat ? chatModel : nil
        // The files go up now; the message that names them waits for the sign-in.
        let holds = outgoingModel != nil && holdsMessages
        let canStageBubble = !holds && (outgoingModel.map { !$0.initialLoadFailed } ?? false)
        let outgoingID = canStageBubble ? withAnimation(ChatSendMotion.bubble(reduceMotion: reduceMotion)) {
            outgoingModel?.stageOutgoing(text: text, author: .owner, files: attachments)
        } : nil
        if outgoingID != nil { acceptChatSend() }
        sending = true
        promptSendEpoch += 1
        // Each file has been uploading since it was added: the sender posts the ones that
        // landed at once, waits on the rest (the Send button shows what is left), and only
        // uploads a file whose pre-upload failed or the host lost.
        let sender = replyUploader.sender(client: client, into: $replyAttachments, post: { _, attachment in
            try await client.gramPost(
                text: "Attachment from the terminal composer.", to: target, attachment: attachment
            ).id
        })
        let waitForEarlierKeys = capturePendingKeysWait()
        Task {
            await waitForEarlierKeys()
            replyFailedAttachmentID = nil
            defer { sending = false; replySendingAttachmentID = nil }
            if let outgoingModel, let outgoingID,
               !(await outgoingModel.prepareOutgoing(outgoingID, client: client, requireSnapshot: false)) { return }
            let result = await sender.send(
                attachments,
                sending: { replySendingAttachmentID = $0.id }
            ) { file in
                guard let index = replyAttachments.firstIndex(where: { $0.id == file.id }) else { return }
                replyAttachments[index] = file
            }
            let delivered: [GramAttachmentPrompt.Delivered]
            switch result {
            case .success(let files):
                delivered = files
            case .failure(let failure):
                replyFailedAttachmentID = failure.attachment.id
                setActionNote(failure.note("send failed: \(failure.error)"))
                outgoingModel?.updateOutgoing(outgoingID, state: .notDelivered("Attachment upload did not complete."))
                return
            }
            replySendingAttachmentID = nil

            let prompt = GramAttachmentPrompt.text(text, delivered: delivered)
            if holds {
                let names = attachments.map(\.name).joined(separator: ", ")
                holdMessage(text.isEmpty ? names : text + "\n" + names, prompt: prompt)
                if reply == text { reply = "" }
                let heldIDs = Set(attachments.map(\.id))
                replyAttachments.removeAll { heldIDs.contains($0.id) }
                replyUploader.forget(heldIDs)
                return
            }
            // A rejection that may still have reached the agent (`PromptRejection`)
            // counts as DELIVERED here, exactly like a confirmed submit: the prompt is
            // in the agent's PTY, so keeping the chips and the caption would make the
            // one-tap retry submit it a second time (the grams themselves are
            // remembered by message id; it is the prompt that would duplicate). Only a
            // genuine non-delivery keeps everything for the retry.
            do {
                try await submitPrompt(pane: paneID, text: prompt, outgoingModel: outgoingModel, outgoingID: outgoingID)
            } catch let apiError as APIError {
                outgoingModel?.updateOutgoing(outgoingID, state: TranscriptSendState(rejection: apiError))
                let rejection = PromptRejection(apiError)
                guard rejection.mayHaveReachedAgent else {
                    setActionNote(GramAttachmentSender.progressNote(
                        Self.promptRejectionNote(for: apiError, inChat: showingChat),
                        delivered: delivered.count, total: attachments.count))
                    return
                }
                if rejection == .leftInComposer {
                    setUnsubmittedPromptNotice(Self.promptRejectionNote(for: apiError, inChat: showingChat),
                                               outgoingModel: outgoingModel, outgoingID: outgoingID)
                } else {
                    setPromptDeliveryNotice(Self.promptRejectionNote(for: apiError, inChat: showingChat),
                                            outgoingModel: outgoingModel, outgoingID: outgoingID)
                }
            } catch {
                outgoingModel?.updateOutgoing(outgoingID, state: .unconfirmed)
                setPromptDeliveryNotice("couldn't confirm delivery — check the terminal before sending again",
                                        outgoingModel: outgoingModel, outgoingID: outgoingID)
            }
            // The prompt request returned: look for it in the transcript now.
            if let outgoingModel {
                Task { await outgoingModel.refresh(client: client) }
            }
            // Only a definite pre-write rejection keeps the chips and caption
            // for a one-tap retry. A lost response may follow a PTY write, so
            // unknown delivery also clears them rather than duplicating a prompt.
            let deliveredIDs = Set(attachments.map(\.id))
            replyAttachments.removeAll { deliveredIDs.contains($0.id) }
            // Each post consumed its upload: nothing left on the host to discard.
            replyUploader.forget(deliveredIDs)
            if reply == text { reply = "" }
            try? await Task.sleep(nanoseconds: 300_000_000)
            await refresh()
        }
    }


    /// While the Ctrl toggle is armed, consume the next TYPED character and send it
    /// as its control byte instead of adding it to the message. Only reacts to a
    /// single added character (typing) — not deletion or the programmatic clear
    /// after a send — so a backspace can never be misread as a chord.
    private func handleReplyChange(old: String, new: String) {
        // A dictation append (even a single-char first partial) must never be read as a
        // ctrl chord — only real typing arms and fires one.
        guard !replyDictating else { return }
        guard !showingChat, ctrlArmed else { return }
        // Treat ONLY a clean single-char APPEND as a chord: `new` must be `old`
        // plus one trailing character. A mid-cursor insertion or paste (where the
        // added char is NOT the suffix) must NOT be read as a chord — otherwise
        // `removeLast()` would delete the wrong character and `new.last` would send
        // the wrong Ctrl byte (a spurious ^C could interrupt the pane; review HIGH).
        // In that case leave the text untouched and just disarm.
        guard new.count == old.count + 1, new.hasPrefix(old), let typed = new.last else {
            ctrlArmed = false
            return
        }
        guard let ctrl = InputRouter.controlByte(for: typed) else {
            // No control code for this character (a digit, space, emoji…): disarm
            // without consuming it, so the character stays as ordinary text.
            ctrlArmed = false
            return
        }
        ctrlArmed = false
        reply.removeLast()     // the appended char was a chord, not message text
        send(.rawSequence(String(ctrl)))
    }

    /// Captures `terminalInput`'s queued key-row taps synchronously before a composer send
    /// starts, and returns a wait that also drains `keyQueue` when the send task runs.
    @MainActor
    private func capturePendingKeysWait() -> (@MainActor () async -> Void) {
        let earlierTaps = terminalInput.queuedTaps(for: paneID)
        return {
            await keyQueue.waitForPending()
            await PaneInputSender.DeliveryReceipt.settleAll(
                earlierTaps,
                within: PaneInputSender.queuedTapsWaitLimit
            )
        }
    }

    /// A successful PTY write is not proof that the agent submitted a turn.
    /// For owner sessions, return as soon as the prompt is written to the terminal
    /// (showing it sent immediately) and verify submission via `agent.get` in the
    /// background so unsubmitted/unverified failures are still surfaced without
    /// blocking the composer for 1.2–6 s on every send.
    private func submitPrompt(pane: String, text: String,
                              outgoingModel: ChatModel? = nil, outgoingID: String? = nil) async throws {
        outgoingModel?.updateOutgoing(outgoingID, state: .sending, wireText: text)
        if client.actsAsGuest {
            let result = try await client.prompt(
                pane: pane, text: text,
                waitUntil: HerdrClient.anyAgentStatus, timeoutMs: 6000)
            let hasTrackedBubble = isOutgoingTracked(outgoingID, in: outgoingModel)
            let alreadyMatched = isOutgoingMatched(outgoingID, in: outgoingModel)
            switch result {
            case .submitted:
                if !client.isDemo { UsagePingLaunch.firstStep(.messageSent) }
                setActionNote(nil)
                outgoingModel?.updateOutgoing(outgoingID, state: .submitted)
            case .writtenToPty:
                if !client.isDemo { UsagePingLaunch.firstStep(.messageSent) }
                outgoingModel?.notePromptCallSucceeded(outgoingID)
                outgoingModel?.updateOutgoing(outgoingID, state: .unconfirmed)
                setActionNote((hasTrackedBubble || alreadyMatched) ? nil : "Sent to terminal; agent submission not verified",
                              outgoingID: hasTrackedBubble ? outgoingID : nil)
            case nil:
                outgoingModel?.updateOutgoing(outgoingID, state: .unconfirmed)
                setActionNote((hasTrackedBubble || alreadyMatched) ? nil : "couldn't confirm delivery — check the terminal before sending again",
                              outgoingID: hasTrackedBubble ? outgoingID : nil)
            }
            return
        }
        // Read before the call: a send that starts meanwhile is the newer one.
        let sendEpoch = promptSendEpoch
        let receipt = try await client.promptWithReceipt(pane: pane, text: text)
        outgoingModel?.notePromptCallSucceeded(outgoingID)
        // Record every delivered owner prompt (including `.writtenToPty`) once on return,
        // matching `GitHubStarPrompt.swift` and `deliverPrefillOnce` (#1455).
        GitHubStarPrompt.recordPrompt(author: .owner, delivery: receipt.delivery, in: .standard)
        if !client.isDemo { UsagePingLaunch.firstStep(.messageSent) }
        // A newer prompt written to this pane supersedes any earlier in-flight verification
        // so a quick second send never surfaces a false warning for the first (#1453).
        for prior in promptVerifyTasks.values { prior.cancel() }
        promptVerifyTasks.removeAll()
        var verifier = PromptSendVerifier(prompted: receipt.agent)
        if receipt.delivery == .submitted || verifier.alreadySubmitted() {
            setActionNote(nil)
            outgoingModel?.updateOutgoing(outgoingID, state: .submitted)
            return
        }
        // Prompt reached the PTY: keep a neutral `.unconfirmed` ("Confirmation pending")
        // bubble while background verification runs rather than claiming "Accepted by agent"
        // before submission is verified.
        setActionNote(nil)
        let noticeGate = PromptNoticeGate(sendEpoch: sendEpoch, promptedAgent: receipt.agent)
        outgoingModel?.updateOutgoing(outgoingID, state: .unconfirmed)
        let verifyToken = UUID()
        let promptedAgent = receipt.agent
        let paneClient = client
        let task = Task { @MainActor in
            defer { promptVerifyTasks.removeValue(forKey: verifyToken) }
            let outcome = await PromptSendVerifier.run(
                prompted: promptedAgent,
                isMatched: { @MainActor in isOutgoingMatched(outgoingID, in: outgoingModel) },
                fetchAgent: { try? await paneClient.agentGet(target: pane) }
            )
            guard !Task.isCancelled else { return }
            switch outcome {
            case .cancelled, .alreadyMatched:
                return
            case .submitted:
                outgoingModel?.updateOutgoing(outgoingID, state: .submitted)
            case .unsubmitted:
                outgoingModel?.updateOutgoing(outgoingID, state: .unconfirmed)
                guard noticeGate.shouldSurface(
                    outcome: outcome,
                    currentSendEpoch: promptSendEpoch,
                    currentAgent: agent,
                    isConfirmed: isOutgoingMatched(outgoingID, in: outgoingModel)
                ) else { return }
                setUnsubmittedPromptNotice(
                    showingChat
                        ? "Left in the agent's prompt"
                        : "left unsubmitted in the agent's prompt — tap Enter to send it",
                    outgoingModel: outgoingModel,
                    outgoingID: outgoingID
                )
            case .writtenToPty:
                outgoingModel?.updateOutgoing(outgoingID, state: .unconfirmed)
                guard noticeGate.shouldSurface(
                    outcome: outcome,
                    currentSendEpoch: promptSendEpoch,
                    currentAgent: agent,
                    isConfirmed: isOutgoingMatched(outgoingID, in: outgoingModel)
                ) else { return }
                setPromptDeliveryNotice("Sent to terminal; agent submission not verified",
                                        outgoingModel: outgoingModel, outgoingID: outgoingID)
            }
        }
        promptVerifyTasks[verifyToken] = task
    }

    /// Maps a prompt rejection to a note the reader can act on — no more silent
    /// non-delivery, and no false "send failed" for text the agent may already have.
    ///
    /// Driven by the same `PromptRejection` the send paths use to decide whether to
    /// hand the text back, so the note can never say "failed" while the composer stays
    /// empty, or "sent" while the text comes back for a resend.
    private static func promptRejectionNote(for error: APIError, inChat: Bool = false) -> String {
        switch PromptRejection(error) {
        case .unconfirmed:
            return "Couldn't tell whether the prompt reached the terminal — check before sending again"
        case .writtenUnverified:
            return "Sent to terminal; agent submission not verified"
        case .submittedStatusUnknown:
            return "Prompt submitted; requested agent state not confirmed — check the terminal"
        case .leftInComposer:
            return inChat
                ? "Left in the agent's prompt"
                : "left unsubmitted in the agent's prompt — tap Enter to send it"
        case .notDelivered:
            break
        }
        switch error.code {
        case "agent_blocked", "agent_input_pending":
            // The agent is showing a menu (plan-approval / question). In Chat mode,
            // routing stays on `agent.prompt` so the daemon's refusal restores the draft
            // cleanly rather than silently typing into the PTY without Enter.
            return inChat
                ? "Agent is asking a question — answer above or in Terminal"
                : "agent is asking — type your answer or use the keys, then Enter"
        case "agent_not_ready":
            return "agent not ready, try again"
        case "agent_prompt_not_received":
            return "not delivered, try again"
        default:
            return "send failed: \(error)"
        }
    }

    // MARK: data

    /// The live terminal (`LiveTerminalView`) renders the pane output itself from
    /// the raw byte stream, so refreshing here is only about the agent: re-resolve
    /// it so the status badge and input mode track the live pane. (There is no
    /// snapshot read anymore — the stream is the source of truth for output.)
    ///
    /// `listSentAfter` defaults to now: after a send or a return to the front the page
    /// needs a list taken from here on.
    private func refresh(listSentAfter: ContinuousClock.Instant = .now) async {
        await reresolveAgent(listSentAfter: listSentAfter)
    }

    /// Re-resolves this pane's agent so the status badge and input mode track the
    /// live pane — a fresh spawn flips rawKeys→intent HERE once its composer is up.
    /// A failed lookup or an absent pane KEEPS the prior value: never downgrade a
    /// known agent to nil (would drop intent → rawKeys). It ALSO keeps the prior
    /// agent when the live entry is the same agent but has transiently LOST its
    /// composer (a server hiccup / restart) — flipping intent → rawKeys there would
    /// re-expose the raw-send path for a pane that was promptable a tick ago.
    private func reresolveAgent(listSentAfter: ContinuousClock.Instant) async {
        guard let live = try? await client.agentListing(sentAfter: listSentAfter).agents
            .first(where: { $0.paneID == paneID }) else { return }
        adoptLiveAgent(live)
        paneAgentStore?.sync(agent: live)
    }

    private func adoptLiveAgent(_ live: AgentInfo) {
        guard AgentPaneTracker.shouldAdopt(live: live, over: agent, router: router) else { return }
        agent = live
        localWakePhase = localWakePhase.applying(info: live)
        wakeStore?.sync(agent: live)
    }

    /// One prompt-only delivery attempt for a pending pre-fill. The tested
    /// `prefillDelivery` decision governs it: with a pending pre-fill it yields
    /// `.prompt` (deliver) or `.waitForComposer` (do nothing) — NEVER a raw path —
    /// so a pre-filled task can never be typed into a booting shell. Returns whether
    /// it delivered.
    @discardableResult
    private func deliverPrefillOnce() async -> Bool {
        // A list sent within the last second is current enough: on the page's first tick
        // that is the one its status resolve just fetched, not a second ~55 KB list.
        let ready = (try? await client.isPromptable(pane: paneID, listSentAfter: .now - .seconds(1))) == true
        switch router.prefillDelivery(pendingPrefill: pendingPrefill, isPromptable: ready) {
        case .prompt:
            promptSendEpoch += 1
            do {
                let delivery = try await client.prompt(pane: paneID, text: reply)
                // The owner's task from New Agent is a prompt like any other (#602).
                GitHubStarPrompt.recordPrompt(author: .owner, delivery: delivery, in: .standard)
                if !client.isDemo { UsagePingLaunch.firstStep(.messageSent) }
                reply = ""
                pendingPrefill = false
                setActionNote(nil)
                await refresh()
                return true
            } catch {
                return false   // composer present but herdr not ready yet, or transient
            }
        case .waitForComposer, .normalReply:
            return false
        }
    }

    /// Auto-delivers a pre-filled task once the agent becomes promptable. Polls
    /// (refreshing the visible pane each tick so the boot is watchable) and delivers
    /// ONLY via prompt. Bounded polling: after ~120s it stops polling to save
    /// round-trips but KEEPS the task protected (pendingPrefill stays true), so the
    /// re-enabled Send still routes through the prompt-only path — never rawKeys.
    /// Nothing is lost and the shell-execution hazard cannot reappear.
    private func deliverPrefillIfNeeded() async {
        guard pendingPrefill else { return }
        autoDelivering = true
        defer { autoDelivering = false }
        let maxTicks = 80                       // 80 × 1.5s ≈ 120s
        var ticks = 0
        while pendingPrefill && !Task.isCancelled {
            if reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { pendingPrefill = false; return }
            if showingChat, ompSetup != nil {
                pendingPrefill = false
                holdMessage(reply)
                return
            }
            if await deliverPrefillOnce() { return }
            setActionNote("starting \(title)…")
            ticks += 1
            if ticks >= maxTicks {
                // Give up the AUTO-deliver but NEVER trap the reader: release the lock so
                // the reply bar is fully usable and a manual Send goes through the normal
                // path. The typed task stays in the field for one tap.
                pendingPrefill = false
                setActionNote("couldn't auto-send, tap Send to deliver it")
                return
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { return }     // don't spin after teardown
            // The live terminal already shows the boot as it streams; no snapshot
            // read is needed to keep the pane visible while we wait to deliver.
        }
    }

    /// The page shows Chat, also when it was already open in the terminal (a page mounting now
    /// reads the same choice from `ChatPreference`). A "tell" message lands in this pane's
    /// composer, after anything already typed; with "press enter" it goes out at once through the
    /// Send path, which leaves a typed draft untouched and hands the message back to the composer
    /// when the send definitely did not land (refused, agent not ready). A send that cannot go
    /// now (one in flight, a pre-fill still delivering, attachments waiting for their own
    /// caption) keeps the message in the composer instead.
    private func takeVoiceHandoff() {
        let center = VoiceCommandCenter.shared
        if center.takeChatRequest(for: paneID), mode != .chat { setMode(.chat) }
        guard let draft = center.takeDraft(for: paneID) else { return }
        let message = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        if draft.submit, !sending, !autoDelivering, !loadingReplyAttachment, !replyDictating,
           replyAttachments.isEmpty {
            ctrlArmed = false
            sendTapped(message, restoresUnsentText: true)
        } else {
            reply = reply.isEmpty ? message : reply + " " + message
        }
    }

    /// The reply-bar send action. A pending pre-fill is delivered PROMPT-ONLY
    /// (never rawKeys, at any time); a normal reply uses the usual routing.
    private func sendTapped(_ text: String? = nil, restoresUnsentText: Bool = false) {
        // A spoken or saved "/compact" is a command too.
        if offersCommands, case .run(let command) = chatModel.commands.submission(of: text ?? reply) {
            runOrAsk(command)
            return
        }
        // An explicit Send ALWAYS takes over from any pending auto-deliver and goes
        // through the normal prompt path (`send` → agent.prompt, server-gated). It must
        // never be gated on the pre-fill delivery succeeding — that is exactly what could
        // trap the reader on a stuck pre-fill with the reply bar locked.
        pendingPrefill = false
        send(.submitText(text ?? reply), restoresUnsentText: restoresUnsentText)
    }

    // MARK: Signing omp in from Chat

    /// Why this page's omp cannot answer; nil when it can, and for every other program.
    private var ompSetup: AgentSetupRequired? {
        guard ChatPreference.isOmp(agent?.agent), !client.actsAsGuest else { return nil }
        return agent?.setupRequired
    }

    /// Messages wait while omp has no login, and behind those that still wait.
    private var holdsMessages: Bool {
        ompSetup != nil || chatModel.signIn.nextID != nil
    }

    /// The most the card may take: all between the header and the composer.
    private var setupCardRoom: CGFloat {
        pageHeight - topInset - (bottomSlotHeight - setupCardHeight) - DesignTokens.Space.stackMedium
    }

    @ViewBuilder
    private var setupCardView: some View {
        if showingChat, isForeground, let setup = ompSetup, let signInCapable,
           let card = agent?.setupCard(canSignIn: signInCapable) {
            ChatSetupCard(card: card, needsSignIn: setup.needsSignIn, model: chatModel.signIn,
                          client: client, target: paneID, maxHeight: setupCardRoom,
                          refresh: { _ = await freshSetup() },
                          onOpenTerminal: { setMode(.terminal) })
                .padding(.horizontal, 12)
                .padding(.vertical, Self.replyBarTopPadding)
                .transition(AppMotion.opacityTransition)
        }
    }

    private var signInTasks: ChatSignInPageTasks {
        ChatSignInPageTasks(model: chatModel.signIn, client: client, agentKey: agent?.terminalID ?? paneID,
                            setup: ompSetup, canSend: ChatPreference.isOmp(agent?.agent) && ompSetup == nil,
                            matched: chatModel.matchedOutgoingIDs, capable: $signInCapable,
                            onReady: noteSignedIn, release: releaseWaitingMessage)
    }

    /// Asks the machine itself, past the kept agent list.
    private func freshSetup() async -> AgentSetupRequired? {
        guard let live = try? await client.agentGet(target: paneID) else { return ompSetup }
        adoptLiveAgent(live)
        paneAgentStore?.sync(agent: live)
        return live.setupRequired
    }

    private func noteSignedIn() {
        let model = chatModel
        Task {
            guard let service = await model.signIn.finish() else { return }
            AppHaptics.notification(.success)
            await model.commands.noteSignedIn(to: service, rows: model.rowIDs,
                                              client: commandsCapable ? client : nil, target: paneID)
        }
    }

    private func handleSignIn(_ action: ChatSignInAction) {
        switch action {
        case .changeModel:
            guard reply.isEmpty else { return setActionNote("Send or clear your message first.") }
            reply = "/model "
            replyFocused = true
            terminalInputFocused = false
        case .send(let id):
            guard !sending, let message = chatModel.signIn.claim(id) else { return }
            sendWaiting(message)
        case .takeBack(let id):
            guard let message = chatModel.signIn.takeBack(id) else { return }
            reply = reply.isEmpty ? message.prompt : reply + "\n" + message.prompt
            replyFocused = true
        }
    }

    /// Keeps a message until omp can answer. `prompt` is what omp gets, when it is not the text.
    private func holdMessage(_ text: String, prompt: String? = nil) {
        withAnimation(ChatSendMotion.bubble(reduceMotion: reduceMotion)) {
            chatModel.signIn.hold(WaitingMessage(text: text, prompt: prompt ?? text))
        }
        acceptChatSend()
        if reply == text { ChatSendMotion.clearComposer(inChat: true) { reply = "" } }
        setActionNote(nil)
    }

    /// Sends the next waiting message once omp itself says it can answer. Its going changes
    /// `nextID`, which runs this again for the one after it.
    private func releaseWaitingMessage() async {
        let signIn = chatModel.signIn
        while signIn.nextID != nil {
            try? await Task.sleep(for: .seconds(signIn.retryPause))
            while sending || autoDelivering, !Task.isCancelled { try? await Task.sleep(for: .seconds(0.3)) }
            guard !Task.isCancelled else { return }
            if let live = try? await client.agentGet(target: paneID), live.setupRequired == nil,
               ChatPreference.isOmp(live.agent), !Task.isCancelled, !sending, let message = signIn.claim() {
                return sendWaiting(message)
            }
            signIn.slowDown()
        }
    }

    /// `message` is claimed: it goes out this once, and comes back only when the machine says
    /// that omp did not get it.
    private func sendWaiting(_ message: WaitingMessage) {
        let model = chatModel, signIn = model.signIn
        let outgoingID = model.initialLoadFailed ? nil : model.stageOutgoing(text: message.text, author: .owner)
        signIn.drew(message, as: outgoingID)
        sending = true
        promptSendEpoch += 1
        let waitForEarlierKeys = capturePendingKeysWait()
        func comesBack() {
            if let outgoingID { model.withdrawOutgoing(outgoingID) }
            signIn.refused(message)
        }
        Task {
            defer { sending = false }
            await waitForEarlierKeys()
            if let outgoingID, !(await model.prepareOutgoing(outgoingID, client: client, requireSnapshot: false)) {
                return comesBack()
            }
            // The chat could not load and gave its bubble up: the message is shown as a waiting one.
            if outgoingID != nil, !isOutgoingTracked(outgoingID, in: model) { signIn.drew(message, as: nil) }
            do {
                try await submitPrompt(pane: paneID, text: message.prompt, outgoingModel: model, outgoingID: outgoingID)
                signIn.sent(message)
            } catch let error as APIError {
                let rejection = PromptRejection(error)
                guard rejection.mayHaveReachedAgent else {
                    comesBack()
                    await refresh()
                    return
                }
                model.updateOutgoing(outgoingID, state: TranscriptSendState(rejection: error))
                let note = Self.promptRejectionNote(for: error, inChat: true)
                switch rejection {
                case .leftInComposer:
                    signIn.sent(message)
                    setUnsubmittedPromptNotice(note, outgoingModel: model, outgoingID: outgoingID)
                case .unconfirmed:
                    signIn.unconfirmed(message)
                    setPromptDeliveryNotice(note, outgoingModel: model, outgoingID: outgoingID)
                default:
                    signIn.sent(message)
                    setPromptDeliveryNotice(note, outgoingModel: model, outgoingID: outgoingID)
                }
            } catch {
                model.updateOutgoing(outgoingID, state: .unconfirmed)
                signIn.unconfirmed(message)
                setPromptDeliveryNotice("couldn't confirm delivery — check the terminal before sending again",
                                        outgoingModel: model, outgoingID: outgoingID)
            }
            await refresh()
            await model.refresh(client: client)
        }
    }

    // MARK: omp's "/" commands in Chat

    /// The message box takes omp's "/" commands: this page's own chat with an omp agent that is
    /// awake, on a machine that runs them. Attachments and dictation make the text a message.
    private var offersCommands: Bool {
        commandsCapable && showingChat && isForeground && ChatPreference.isOmp(agent?.agent)
            && wakePhase.isAwake && !replyDictating && replyAttachments.isEmpty
    }

    private var commandsDrawer: some View {
        ChatCommandsDrawer(model: chatModel.commands, text: reply, offered: offersCommands,
                           onOpen: { chatModel.commands.load(client: client, target: paneID) },
                           onChoose: { chooseCommand($0) },
                           onBack: { reply = "/" },
                           onConfirm: { runCommand($0) })
    }

    /// A hardware keyboard's keys while the list is open.
    private var commandKeys: ComposerTextField.ListKeys? {
        let commands = chatModel.commands
        guard offersCommands, commands.drawer(for: reply) != nil else { return nil }
        let row = commands.highlighted(for: reply)
        return ComposerTextField.ListKeys(
            up: row == nil ? nil : { commands.move(-1, text: reply) },
            down: row == nil ? nil : { commands.move(1, text: reply) },
            canPick: { commands.asked != nil || commands.highlighted(for: reply) != nil },
            pick: { _ = takeCommand(reply) },
            close: { commands.close(over: reply) },
            complete: row == nil ? nil : { reply = commands.highlighted(for: reply)?.completion ?? reply })
    }

    private func openCommands() {
        reply = "/"
        replyFocused = true
        terminalInputFocused = false
    }

    /// Return and Send while the box may hold a command: confirms the open question, takes the
    /// highlighted row, or runs the text. False when `text` is an ordinary message.
    private func takeCommand(_ text: String) -> Bool {
        guard offersCommands else { return false }
        let commands = chatModel.commands
        if let asked = commands.asked {
            runCommand(asked)
            return true
        }
        // Whether it is a command is not known yet.
        if commands.drawer(for: text) == .loading { return true }
        guard let choice = commands.highlighted(for: text)?.choice ?? commands.submission(of: text)
        else { return false }
        chooseCommand(choice)
        return true
    }

    private func chooseCommand(_ choice: AgentCommandMenu.Choice) {
        switch choice {
        case .insert(let text): reply = text
        case .run(let command): runOrAsk(command)
        }
    }

    private func runOrAsk(_ command: String) {
        let working = agent?.agentStatus == "working" || chatModel.working != nil
        if working, chatModel.commands.interrupts(command) {
            chatModel.commands.ask(command)
        } else {
            runCommand(command)
        }
    }

    private func runCommand(_ command: String) {
        let model = chatModel
        let working = agent?.agentStatus == "working" || model.working != nil
        // A spoken command leaves a typed message in the box.
        if AgentCommandMenu.opens(for: reply) { reply = "" }
        model.commands.close(over: reply)
        setActionNote(nil)
        Task {
            guard let refusal = await model.commands.run(command, client: client, target: paneID,
                                                         rows: model.rowIDs, working: working) else { return }
            if refusal.restoresText, reply.isEmpty { reply = command }
            setActionNote(refusal.note)
        }
    }

    /// A Chat send staged its bubble: the light impact and the Send press (none under
    /// Reduce Motion).
    private func acceptChatSend() {
        if ChatSendMotion.acceptSend(reduceMotion: reduceMotion) { sendPresses += 1 }
    }
}

/// Settings (proposal B, #572): the connected machine as a card, "suggestions" for what
/// waits, then short grouped lists with inline pickers. Preferences persist locally via
/// @AppStorage.
/// The pages Settings opens. On iPhone each is a NavigationStack push from the root list;
/// on the iPad split the sidebar IS the root list and each selects the detail column.
/// `machines` is the machine's profile page (hero, the herdr update card, Connection,
/// Federation); Gestures and the outbound links are not pages.
enum SettingsSection: Hashable, CaseIterable {
    case machines, accounts, notifications, sharedAccess, textSize, voice, typingLatency, support
    /// The guest variant's share card opens this page in place of Machines.
    case sharedWithYou
    /// The HerdrUp account (#698): sign-in, this device and the others, sign-out, deletion.
    case herdrupAccount
    /// Connected AI apps (MCP slice 4): remote URL and per-machine connections.
    case aiApps

    var label: String {
        switch self {
        case .machines:      return "Machines"
        case .accounts:      return "Accounts"
        case .notifications: return "Notifications"
        case .sharedAccess:  return "Shared"
        case .textSize:      return "Text size"
        case .voice:         return "Voice"
        case .typingLatency: return "Typing latency"
        case .support:       return "Support the project"
        case .sharedWithYou: return "Shared with you"
        case .herdrupAccount: return "HerdrUp account"
        case .aiApps:        return "AI apps"
        }
    }

    /// The 24 pt glyph each row leads with.
    var icon: String {
        switch self {
        case .machines:      return "server.rack"
        case .accounts:      return "key.horizontal"
        case .notifications: return "bell"
        case .sharedAccess:  return "person.2"
        case .textSize:      return "textformat.size"
        case .voice:         return "waveform"
        case .typingLatency: return "gauge.with.needle"
        case .support:       return "heart"
        case .sharedWithYou: return "person.crop.circle"
        case .herdrupAccount: return "person.crop.circle.badge.checkmark"
        case .aiApps:        return "cpu"
        }
    }
}

/// A compact reference of the iPad hardware-keyboard shortcuts, shown by ⌘/.
struct ShortcutsSheet: View {
    var onClose: () -> Void = {}
    @ObservedObject private var voiceShortcut = VoiceKeyboardShortcutStore.shared

    private var rows: [(keys: String, label: String)] {
        var rows: [(keys: String, label: String)] = [
            ("⌘ K", "Show or hide the sidebar"),
            ("⌘ /", "This shortcut list"),
            ("⌘ F", "Search Gram (in Gram)"),
            ("⌘ +", "Increase terminal font size"),
            ("⌘ −", "Decrease terminal font size"),
            ("⌘ 0", "Reset terminal font size"),
        ]
        if let shortcut = voiceShortcut.shortcut {
            rows.append((shortcut.displayString, "Start or finish a voice command (Settings › Voice)"))
        }
        return rows
    }

    var body: some View {
        ZStack {
            Palette.ground.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Keyboard Shortcuts")
                        .font(Typography.app(20, .semibold))
                        .foregroundStyle(Palette.text)
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Palette.textDim)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 14)
                Divider().overlay(Palette.hairlineQuiet)
                VStack(spacing: 0) {
                    ForEach(rows, id: \.keys) { row in
                        HStack(spacing: 14) {
                            Text(row.keys)
                                .font(Typography.machine(14, .semibold))
                                .foregroundStyle(Palette.text)
                                .frame(minWidth: 54, alignment: .leading)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 8).fill(Palette.surfaceRaised))
                            Text(row.label)
                                .font(Typography.app(15))
                                .foregroundStyle(Palette.textDim)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }
}

/// The back affordance on a pushed Settings detail (iPhone). It is its OWN view so its
/// `@Environment(\.dismiss)` resolves to the NavigationStack push it sits under and pops
/// exactly that — reading dismiss on `SettingsView` itself would target the enclosing
/// tab/sheet, the wrong level. The iPad split passes `showBack: false` (its sidebar is
/// the navigation, so there is nothing to pop).
private struct SettingsBackButton: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        SectionBarButton(icon: "chevron.left", label: "Back") { dismiss() }
    }
}

/// Left-edge swipe-back for a pushed Settings detail screen. Holds its OWN
/// `@Environment(\.dismiss)` — like `SettingsBackButton` — so the swipe pops
/// exactly the NavigationStack push it sits under, not the enclosing tab/sheet.
/// Reuses the app's window-level `EdgeSwipeBack` recognizer (the same one the
/// terminal pane uses), which works even though the nav bar is hidden.
private struct DetailSwipeBack: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        EdgeSwipeBack { dismiss() }
    }
}

/// Store a builder, not the large Settings tuple, in the navigation tree.
/// SwiftUI evaluates this body separately when a resize mounts the compact index.
private struct SettingsIndexContent<Content: View>: View {
    private let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View { content() }
}

/// Whose Settings these are: the owner of a connected machine, or a phone that holds only
/// shares (the real index minus what needs a machine of your own).
enum SettingsMode {
    /// The connected machine's client: every owner page reads and acts through it.
    case owner(HerdrClient)
    /// The share's card replaces the machine card and opens Shared with you; Your own machine
    /// replaces Your herd; no suggestions and no Typing latency.
    case guest(GuestSettingsShare)
}

/// One-shot deep link into a specific `SettingsSection` when Settings uses its NavigationStack.
struct SettingsRouteRequest: Equatable {
    let id = UUID()
    let section: SettingsSection
}

struct SettingsView: View {
    let mode: SettingsMode
    /// Live agents, mirrored in from the home view exactly like GramView's — the
    /// Federation section derives its remote-machine (peer) list from these.
    let agents: [AgentInfo]
    var host: String
    var connected: Bool = true
    /// Whether "Reconnect now" is safe to offer. FALSE while the connection is in
    /// the host-key-rejection state — a bare reconnect there would first-contact-
    /// trust whatever key appears next, routing around the very gate the recovery
    /// screen enforces. The row is disabled with a reason in that state.
    var canReconnect: Bool = true
    var onReconnect: () -> Void = {}
    /// Nil when Settings is a persistent tab (no close button); a modal sheet passes
    /// one and the header shows an xmark — mirrors GramView's nav-agnostic contract.
    var onClose: (() -> Void)?
    /// iPad only: the page the sidebar selected, rendered directly in the split's detail
    /// column (no NavigationStack — the split view IS the nav). Nil = iPhone (and the
    /// screenshot mock): the whole root → page flow in a NavigationStack.
    var detail: SettingsSection? = nil
    /// One-shot navigation request that pushes the requested section onto the NavigationStack.
    var routeRequest: SettingsRouteRequest? = nil
    /// The connected machine's herdr update (herdrup#565): the card in Machines. Nil for
    /// guests and in screenshot fixtures drawn without it.
    var serverUpdate: ServerUpdateModel? = nil
    /// iPad only: this instance is the split's SIDEBAR, the root list itself (machine card,
    /// suggestions, groups, inline pickers). Its page rows write the selection the detail
    /// column renders, and the selected row is filled `surfaceRaised`.
    var sidebarSelection: Binding<SettingsSection?>? = nil
    /// Prompt history store and opener for the compact Settings top bar.
    var promptLog: PromptLogStore? = nil
    var promptLogOpener: PromptLogOpener? = nil
    /// True when connected to ordinary `herdrdev/herdr`: fork-only sections stay hidden and
    /// Machines shows one quiet link offering the HerdrUp version as an extra.
    var ordinaryHerdr: Bool = false

    @AppStorage("notify.needsInput") private var notifyNeedsInput = true
    @AppStorage("notify.dies") private var notifyDies = true
    @AppStorage("notify.finishes") private var notifyFinishes = false
    /// With `notify.finishes`: only the owner's own requests (`FinishNotifications.mine`).
    @AppStorage("notify.finishesMineOnly") private var notifyFinishesMineOnly = false
    @AppStorage("notify.gram") private var notifyGram = true
    /// About's "Share anonymous usage count" switch (absent = on). Written through
    /// `UsagePing.setEnabled`, which also deletes or makes the install ID.
    @AppStorage(UsagePing.Key.enabled) private var shareUsageCount = true
    @State private var copied = false
    @State private var navigationPath = NavigationPath()
    @State private var appliedRouteID: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The credential accounts (subscriptions) for the Accounts section. Fetched by
    /// this view itself (`.task` below) via the injected `client`, mirroring how the
    /// Federation section derives from the injected agents. Empty until loaded, and
    /// on an older daemon lacking `accounts.list` (the fetch is `try?`).
    @State private var accounts: [CredentialAccount] = []
    /// A pending "use this account for ALL agents of its harness" bulk swap (nil =
    /// no dialog). Set from an account row's long-press menu; the confirm fans the
    /// per-agent swap out over every same-kind agent.
    @State private var bulkSwapTarget: CredentialAccount?
    /// The account whose in-app sign-in sheet is open (nil = closed).
    @State private var loginAccount: CredentialAccount?
    /// Whether the "Add account" sheet is open.
    @State private var showAddAccount = false
    /// The account staged for a log-out confirmation (nil = none).
    @State private var logoutAccount: CredentialAccount?
    /// The account staged for a remove-from-list confirmation (nil = none).
    @State private var removeAccount: CredentialAccount?
    /// The result summary of the last bulk swap ("Moved 3 of 4 …"), shown in an
    /// alert. nil = no alert.
    @State private var bulkResult: String?
    /// The "how to set up accounts" guide sheet, opened from the Accounts section.
    @State private var showAccountsSetup = false
    /// The gestures tutorial, opened from the Help row (its persistent home now that
    /// it's no longer a tab). Presented as a child sheet over Settings.
    @State private var showGestures = false
    /// The recorder's per-(machine, network) numbers as of the page's last refresh.
    @State private var latencyReports: [TypingLatencyReport] = []
    /// Send and chat-open wait times as of the page's last refresh.
    @State private var waitTimesReport: WaitTimesReport = .empty
    /// "Copied ✓" feedback on the Typing latency page's Copy report row.
    @State private var latencyCopied = false
    /// The "add a machine" federation setup guide, opened from the Federation
    /// section's "How to add a machine" row. A child sheet over Settings.
    @State private var showFederationSetup = false
    /// Saved machines include profiles that have no agents yet; the agent-derived
    /// peer list remains a fallback for an older daemon without `machine.status`.
    @State private var savedMachines: [SavedMachineStatus]?
    @State private var machineRead = 0
    /// Why the last `machine.status` failed, if it did: a machine may be missing from
    /// `savedMachines`, so Shared and Federation say so.
    @State private var savedMachinesFailure: GuestAccessModel.Failure?
    /// `machine.status` was asked for, whatever came back.
    @State private var machinesRead = false
    @State private var pendingFederate: SavedMachineStatus?
    @State private var federationBusyID: String?
    @State private var federationError: String?
    /// Whether the connected machine can send push (`notifications.status`); nil until the first
    /// answer. Refreshed with the permission on appear and on foreground.
    @State private var pushAvailability: PushAvailability?
    /// The connected machine keeps turn origins (`turn_origin`), so "Only my requests" can
    /// filter; nil until asked. False shows that the choice falls back to every finished turn.
    @State private var turnOriginSupported: Bool?
    /// The tip jar (StoreKit 2). Renders nothing until products load, so the section
    /// is invisible before the App Store Connect products exist.
    @ObservedObject private var tipStore = TipStore.shared
    /// The HerdrUp account (#698), for its row and page.
    @ObservedObject private var herdrupAccount = HerdrUpAccount.shared
    /// Voice dictation preferences (On-device vs BYOK OpenRouter + personal dictionary).
    @ObservedObject private var voicePreferences = VoicePreferencesStore.shared
    /// Opens the Privacy/Terms/GitHub links in the system browser. Overridable in
    /// previews/UI-tests so automated runs never actually leave the app.
    @Environment(\.openURL) private var openURL
    /// The system notification permission, so the notify section can prompt for it
    /// (notDetermined) or point to iOS Settings (denied) instead of toggling silently
    /// into a dead end. Refreshed on appear and on foreground (after a Settings trip).
    @State private var notifyAuth: UNAuthorizationStatus = .notDetermined
    @Environment(\.scenePhase) private var scenePhase
    /// The connected daemon's version + commit, from `server.staged_update` (its `staged` build is
    /// retired: updates go through the herdr update card). Fetched by this view (`.task` below) with
    /// `try?`, so a daemon too old to know the method (or a transient failure) simply leaves it nil —
    /// the version line then doesn't render, the same degrade the notify + accounts rows use.
    @State private var stagedUpdate: StagedUpdate?
    /// Settings → Shared: who has what, links nobody opened and the activity log, across machines.
    @StateObject private var guestAccess = GuestAccessModel()
    @Environment(\.guestMachineLabel) private var guestMachineLabel
    #if DEBUG
    /// Bumped at each touch-down under the HERDR_REDRAW_ON_TOUCH mock knob: a Settings pass, as
    /// a load landing mid-tap would make (DebugTouchRedraw).
    @State private var debugTouchRedraws = 0
    #endif

    /// The owner's machine; nil in guest mode, where nothing is read from or done to one.
    private var ownerClient: HerdrClient? {
        if case .owner(let client) = mode { return client }
        return nil
    }

    private var guest: GuestSettingsShare? {
        if case .guest(let share) = mode { return share }
        return nil
    }

    var body: some View {
        #if DEBUG
        let _ = debugTouchRedraws
        #endif
        return Group {
            if let detail {
                // iPad split: the sidebar is the root list, so render ONLY the selected
                // page here (no NavigationStack — the split view IS the nav).
                detailColumn(detail)
            } else if sidebarSelection != nil {
                // iPad split sidebar: the root list, under the column's own top bar.
                ScrollView { rootList }
                    // Pages it does not show change what the list says (an account signed
                    // in on the Accounts page, say): read the accounts again on each pick.
                    .onChange(of: sidebarSelection?.wrappedValue) { _, _ in
                        Task { accounts = (try? await ownerClient?.accountsList()) ?? accounts }
                    }
            } else {
                // iPhone (and the screenshot mock): a NavigationStack whose root is the
                // list; its page rows push the same pages the iPad renders inline.
                indexStack
            }
        }
        #if DEBUG
        // Mock knob HERDR_REDRAW_ON_TOUCH: a Settings pass at every touch-down (DebugTouchRedraw).
        .onAppear { DebugTouchRedraw.installIfEnabled() }
        .onReceive(NotificationCenter.default.publisher(for: DebugTouchRedraw.touchDown)) { _ in
            debugTouchRedraws &+= 1
        }
        #endif
        // The gestures reference lives here now (moved out of the main tab bar);
        // reuse the same self-contained help view the first-run popup shows.
        .sheet(isPresented: $showGestures) {
            GesturesHelpView(onClose: { showGestures = false })
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        // The federation setup guide, opened from the Federation section.
        .sheet(isPresented: $showFederationSetup) {
            FederationSetupView(onClose: { showFederationSetup = false })
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .confirmationDialog(
            pendingFederate.map { "Federate \($0.displayLabel)?" } ?? "",
            isPresented: $pendingFederate.isPresent(),
            presenting: pendingFederate
        ) { machine in
            Button("Allow federation") { Task { await changeFederation(machine, enabled: true) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The coordinator will keep an SSH connection to this machine and can control its Herdr session.")
        }
        .alert(
            "Federation status",
            isPresented: $federationError.isPresent()
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(federationError ?? "")
        }
        // Load the tip products when Settings opens. No-ops after a successful load;
        // re-tries after a prior failure, so products created in ASC later appear.
        .task { await tipStore.loadProducts() }
        // Fetch the credential accounts for the Accounts section when Settings opens.
        // `try?` so an older daemon without `accounts.list` (or a transient failure)
        // just leaves the section empty rather than surfacing an error here.
        .task { accounts = (try? await ownerClient?.accountsList()) ?? [] }
        .task { await reloadMachines() }
        // Fetch the daemon version. `try?` so an older daemon without `server.staged_update`
        // leaves it nil (the version line is simply absent).
        .task { stagedUpdate = try? await ownerClient?.stagedUpdate() }
        // The Shared row's summary; `try?`-style degrade lives in the model.
        .task { await loadGuestAccess() }
        // "How to set up accounts" — a step-by-step guide for adding another
        // subscription on the box (accounts live there, not in the app).
        .sheet(isPresented: $showAccountsSetup) {
            AccountsSetupView(onClose: { showAccountsSetup = false })
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        // Bulk swap: "use this account for all <kind> agents". Confirms (naming the
        // count, since it restarts each one's turn), then fans the per-agent swap
        // out sequentially and reports the outcome in an alert.
        .confirmationDialog(
            bulkSwapTarget.map { "Use \($0.label) for all \($0.kind.capitalized) agents?" } ?? "",
            isPresented: $bulkSwapTarget.isPresent(),
            presenting: bulkSwapTarget
        ) { account in
            let targets = agents.filter { $0.agent == account.kind }
            Button("Move \(targets.count) agent\(targets.count == 1 ? "" : "s")", role: .destructive) {
                let accountID = account.id
                let label = account.label
                let total = targets.count
                // Accounts is an owner page, so its bulk swap always has the owner's client.
                guard case .owner(let client) = mode else { return }
                Task {
                    var moved = 0
                    var failed = 0
                    var lastError: String?
                    for info in targets {
                        do {
                            try await client.restartAgent(target: info.paneID, account: accountID)
                            moved += 1
                        } catch {
                            // Any failure (no_resumable_session OR anything else):
                            // count it generically and keep the REAL error to surface,
                            // rather than mislabelling every failure as "no resumable
                            // session". `\(error)` is the APIError's "code: message" —
                            // same interpolation the per-agent swap uses.
                            failed += 1
                            lastError = "\(error)"
                        }
                    }
                    if failed == 0 {
                        bulkResult = "Moved all \(moved) agent\(moved == 1 ? "" : "s") to \(label)."
                    } else {
                        bulkResult = "Moved \(moved) of \(total). \(failed) couldn't be moved"
                            + (lastError.map { ": \($0)" } ?? "") + "."
                    }
                    accounts = (try? await client.accountsList()) ?? []
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { account in
            let n = agents.filter { $0.agent == account.kind }.count
            Text("Restarts \(n) agent\(n == 1 ? "" : "s") on \(account.label), interrupting turns.")
        }
        .alert(
            "Swap subscription",
            isPresented: $bulkResult.isPresent(),
            presenting: bulkResult
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { result in
            Text(result)
        }
        // Keep the notify section honest: the iOS permission and whether this machine can push,
        // on open and again when the app returns to the foreground (the user may have flipped
        // the permission in iOS Settings, or changed Herdr's push config meanwhile).
        .onAppear {
            refreshNotifyAuth()
            serverUpdate?.refreshIfStale()
        }
        .task { await refreshPushAvailability() }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            refreshNotifyAuth()
            Task { await refreshPushAvailability() }
        }
    }

    // MARK: Root list → pages (iPhone NavigationStack)

    /// The iPhone Settings root: the list a NavigationStack starts on. Its page rows are
    /// value-based `NavigationLink`s; the one `navigationDestination` renders the shared
    /// page bodies with a back button.
    private var indexStack: some View {
        NavigationStack(path: $navigationPath) {
            ZStack {
                Palette.ground.ignoresSafeArea()
                VStack(spacing: 0) {
                    header
                    Divider().overlay(Palette.hairlineQuiet)
                    ScrollView {
                        SettingsIndexContent { rootList }
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: SettingsSection.self) { section in
                detailScreen(section, showBack: true)
            }
        }
        .onChange(of: routeRequest, initial: true) { _, request in
            guard let request, appliedRouteID != request.id else { return }
            appliedRouteID = request.id
            navigationPath = NavigationPath([request.section])
        }
    }

    /// Proposal B's root (#572): the machine card, the suggestions that wait, then Your herd,
    /// Preferences, Help and About as short groups over the version footer. The iPhone
    /// NavigationStack root and the iPad sidebar are this same list. A guest gets the share's
    /// card and Your own machine instead of the first three.
    private var rootList: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let guest {
                guestShareCard(guest)
                ownMachineGroup(guest)
            } else {
                machineCard
                suggestionsGroup
                if !ordinaryHerdr {
                    herdGroup
                }
            }
            herdrupAccountGroup
            preferencesGroup
            helpGroup
            aboutGroup
            versionFooter
        }
        .padding(.top, 14)
        .padding(.bottom, 16)
    }

    /// The iPad detail column: one page, on the app ground, no back button (the sidebar
    /// list is the navigation).
    private func detailColumn(_ section: SettingsSection) -> some View {
        ZStack {
            Palette.ground.ignoresSafeArea()
            detailScreen(section, showBack: false)
        }
    }

    /// Maps a page to its body. Accounts, Notifications and Shared reuse their
    /// section views verbatim.
    @ViewBuilder
    private func detailScreen(_ section: SettingsSection, showBack: Bool) -> some View {
        switch section {
        case .machines:      machinesDetail(showBack: showBack)
        case .accounts:      accountsDetail(showBack: showBack)
        case .notifications: notificationsDetail(showBack: showBack)
        case .sharedAccess:  sharedAccessDetail(showBack: showBack)
        case .textSize:      textSizeDetail(showBack: showBack)
        case .voice:         voiceDetail(showBack: showBack)
        case .typingLatency: typingLatencyDetail(showBack: showBack)
        case .support:       supportDetail(showBack: showBack)
        case .sharedWithYou:
            if let guest {
                detailScaffold(title: "Shared with you", subtitle: "Shared by \(guest.access.ownerName)",
                               showBack: showBack) {
                    SharedWithYouContent(share: guest)
                }
            }
        case .herdrupAccount:
            detailScaffold(title: "HerdrUp account", subtitle: herdrupAccount.signedIn ? herdrupAccount.identityLine : "",
                           showBack: showBack) {
                HerdrUpAccountContent(account: herdrupAccount)
            }
        case .aiApps:
            detailScaffold(title: "AI apps", subtitle: "", showBack: showBack) {
                McpSettingsView()
            }
        }
    }

    /// The HerdrUp account's row (#698): who is signed in, or an offer to sign in. Its own
    /// group under the machine card, for owners and guests alike: both can sync.
    private var herdrupAccountGroup: some View {
        rootGroup("ACCOUNT") {
            pageRow(.herdrupAccount, value: herdrupAccount.signedIn ? "Signed in" : "Sign in")
                .accessibilityIdentifier("settings-herdrup-account")
        }
    }

    /// Preferences › Voice: engine choice (On-device vs BYOK OpenRouter), Keychain API key,
    /// model selection, and personal dictionary.
    private func voiceDetail(showBack: Bool) -> some View {
        detailScaffold(title: "Voice", subtitle: voicePreferences.configuration.summaryLabel, showBack: showBack) {
            VoiceSettingsView(store: voicePreferences, djiMic: DJIMicController.shared)
        }
    }

    /// Preferences › Text size: the app and terminal text sliders.
    private func textSizeDetail(showBack: Bool) -> some View {
        detailScaffold(title: "Text size", subtitle: "", showBack: showBack) {
            appearanceControls
            #if DEBUG
            // The owner's `terminal.fontSize` under a guest's page, which must not move (#735).
            if guest != nil {
                Color.clear.frame(width: 1, height: 1)
                    .accessibilityElement()
                    .accessibilityIdentifier("settings-owner-terminal-font")
                    .accessibilityLabel(String(format: "%g", terminalFontSize))
            }
            #endif
        }
    }

    /// Settings › Machines, the machine's profile page: the hero, the herdr update card
    /// exactly as shipped (#566), Connection (the trouble actions, beside the machine they
    /// act on), then Federation with the herd's reach as its footer. The title carries no
    /// subtitle: the hero says it.
    private func machinesDetail(showBack: Bool) -> some View {
        detailScaffold(title: "Machines", subtitle: "", showBack: showBack) {
            machineHero
            // The herdr update card: signed in-app updates are the only update UI.
            if let serverUpdate, serverUpdate.card != .hidden {
                ServerUpdateCardView(model: serverUpdate, host: host)
            }
            connectionSection
            if ordinaryHerdr {
                ordinaryHerdrExtraLine
            } else {
                federationSection
                federationFooter
            }
        }
        .onAppear { serverUpdate?.refreshIfStale() }
        .refreshable { await pullMachines() }
    }

    private func accountsDetail(showBack: Bool) -> some View {
        detailScaffold(title: "Accounts", subtitle: accountsHeaderSubtitle,
                       subtitleTint: accountsHeaderTint, showBack: showBack) {
            accountsSection
                .sheet(item: $loginAccount) { account in
                    // Accounts is an owner page: the owner's client is always there.
                    if case .owner(let client) = mode {
                        AccountLoginSheet(client: client, account: account) {
                            Task { accounts = (try? await client.accountsList()) ?? [] }
                        }
                        // The chrome every other sheet in the app gets and this one did not:
                        // full height with a grabber, so swipe-down closes it.
                        .presentationDetents([.large])
                        .presentationDragIndicator(.visible)
                    }
                }
                .sheet(isPresented: $showAddAccount) {
                    if case .owner(let client) = mode {
                        AddAccountSheet(client: client) { refreshed, created in
                            accounts = refreshed
                            // Chain into sign-in for the new account once the add sheet
                            // has dismissed (sequential sheets on the same anchor).
                            if let created {
                                Task {
                                    try? await Task.sleep(nanoseconds: 400_000_000)
                                    loginAccount = created
                                }
                            }
                        }
                        .presentationDetents([.large])
                        .presentationDragIndicator(.visible)
                    }
                }
                .confirmationDialog(
                    logoutAccount.map { "Log out \($0.label)?" } ?? "",
                    isPresented: $logoutAccount.isPresent(),
                    titleVisibility: .visible,
                    presenting: logoutAccount
                ) { account in
                    Button("Log out", role: .destructive) {
                        Task { await performLogout(account) }
                    }
                } message: { _ in
                    Text("Clears sign-in only; sign back in anytime.")
                }
                .confirmationDialog(
                    removeAccount.map { "Remove \($0.label)?" } ?? "",
                    isPresented: $removeAccount.isPresent(),
                    titleVisibility: .visible,
                    presenting: removeAccount
                ) { account in
                    Button("Remove", role: .destructive) {
                        Task { await performRemove(account) }
                    }
                } message: { _ in
                    Text("Removes from list; credentials stay on your box.")
                }
        }
    }

    /// Remove an account from the list (`accounts.remove`): the daemon drops it from
    /// config.toml and returns the refreshed list. Credentials are left in place.
    private func performRemove(_ account: CredentialAccount) async {
        guard case .owner(let client) = mode else { return }
        do {
            accounts = try await client.accountsRemove(id: account.id)
        } catch {
            bulkResult = "Couldn't remove \(account.label): \(error)"
        }
    }

    /// Log an account out by running claude's own `auth logout` in a short-lived pane
    /// pinned to the account's config-home (token cleared), then refresh the list.
    private func performLogout(_ account: CredentialAccount) async {
        guard case .owner(let client) = mode, let configDir = account.configDir,
              let cmd = claudeLogoutCommand(kind: account.kind, configDir: configDir)
        else { return }
        var createdPane: String?
        do {
            // Same as sign-in: a short-lived background pane the user never sees.
            let pane = try await client.splitPane(cwd: nil, focus: false)
            createdPane = pane
            try await client.sendText(pane: pane, text: cmd)
            try await client.sendPaneKeys(pane: pane, keys: ["Enter"])
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            accounts = (try? await client.accountsList()) ?? accounts
        } catch let err {
            bulkResult = "Couldn't log out \(account.label): \(err)"
        }
        if let pane = createdPane {
            // Unstructured task so `pane.close` still runs on failure or if the caller's
            // task is cancelled (sheet dismissed / app backgrounded mid-logout).
            await Task { try? await client.closePane(paneID: pane) }.value
        }
    }

    private func notificationsDetail(showBack: Bool) -> some View {
        detailScaffold(title: "Notifications", subtitle: notifyHeaderSubtitle,
                       subtitleTint: notifyBlocked ? Palette.waiting : Palette.textFaint,
                       showBack: showBack) {
            notifySection
        }
    }

    /// Shared pushes a person's page. On iPhone it already sits in Settings' stack; the
    /// iPad detail column has none (the split is the nav), so the page brings its own there.
    @ViewBuilder
    private func sharedAccessDetail(showBack: Bool) -> some View {
        if showBack {
            sharedAccessPage(showBack: true)
        } else {
            NavigationStack { sharedAccessPage(showBack: false) }
        }
    }

    private func sharedAccessPage(showBack: Bool) -> some View {
        detailScaffold(title: "Shared", subtitle: guestAccess.summary, showBack: showBack) {
            if case .owner(let client) = mode {
                GuestAccessSection(client: client, model: guestAccess) { await loadGuestAccess() }
            }
        }
        .task { await loadGuestAccess() }
        .refreshable { await pullMachines() }
    }

    /// Reads the saved machines, then who has access on each: a saved machine that runs no
    /// agents is only known from `machine.status`, and it can still hold guests. A failed read
    /// keeps the last machines; a herdr without `machine.status` has none to name.
    private func reloadMachines(afterChange: Bool = false) async {
        guard case .owner(let client) = mode else { return }
        // A slower initial read must not start another guest load after a successful pull.
        machineRead += 1
        let read = machineRead
        do {
            let machines = try await client.machineStatuses()
            guard read == machineRead, !Task.isCancelled else { return }
            savedMachines = machines
            savedMachinesFailure = nil
        } catch {
            guard read == machineRead, !Task.isCancelled else { return }
            if let api = error as? APIError,
               api.code == "unsupported" || HerdrClient.isUnknownMethod(api, "machine.status") {
                savedMachinesFailure = nil
            } else {
                savedMachinesFailure = GuestAccessModel.Failure(
                    machine: GuestMachine(alias: nil, label: machineName),
                    message: GuestAdminError.message(error))
                if afterChange { federationError = "Change applied, but status could not refresh: \(error)" }
            }
        }
        machinesRead = true
        await loadGuestAccess()
    }

    /// Pull to refresh, in a task of its own: the machines redraw the page before the guests are
    /// read, and SwiftUI may cancel a refresh whose view changes.
    private func pullMachines() async {
        await Task { await reloadMachines() }.value
    }

    /// The connected machine plus every federated peer: each keeps its own guest store,
    /// which the coordinator reaches by the peer's alias.
    private func loadGuestAccess() async {
        guard case .owner(let client) = mode else { return }
        let machines = GuestMachine.directory(
            localLabel: machineName,
            savedMachines: savedMachines ?? [], agentPeers: machinePeers)
        await guestAccess.load(client: client, machines: machines, machinesRead: machinesRead,
                               savedMachinesFailure: savedMachinesFailure)
    }

    /// About › Support the project: the tip jar. Its root row shows only once StoreKit has
    /// products, so the page is never reached empty.
    private func supportDetail(showBack: Bool) -> some View {
        detailScaffold(title: "Support the project", subtitle: "", showBack: showBack) {
            supportSection
        }
    }

    /// A detail screen shell: the custom dark header (title + subtitle + optional back
    /// button) over a scroll of the composed section views. Hides the system nav bar so
    /// the app's own header is the only chrome, matching the Gram / Gestures sheets.
    @ViewBuilder
    private func detailScaffold<Content: View>(
        title: String, subtitle: String, subtitleTint: Color = Palette.textFaint,
        showBack: Bool, @ViewBuilder content: () -> Content
    ) -> some View {
        ZStack {
            Palette.ground.ignoresSafeArea()
            VStack(spacing: 0) {
                detailHeader(title, subtitle: subtitle, tint: subtitleTint, showBack: showBack)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        content()
                    }
                    .padding(.bottom, 16)
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        // Hiding the nav bar kills UIKit's default interactive-pop, so re-add a
        // left-edge swipe-back on pushed detail screens (iPhone). iPad's split
        // view is the nav (showBack:false), so no gesture there.
        .overlay { if showBack { DetailSwipeBack() } }
    }

    /// The detail header: the shared small centred title, with the summary line beneath it.
    /// Back follows the bar's rule (`SectionBackSlot`): left on iPhone, Mac and a
    /// full-screen iPad, the right-hand capsule in an iPad window.
    private func detailHeader(_ title: String, subtitle: String, tint: Color, showBack: Bool) -> some View {
        VStack(spacing: 1) {
            SectionTopBar(title: title, leading: {
                if showBack { SectionBackSlot(.leading) { SettingsBackButton() } }
            }) {
                if showBack { SectionBackSlot(.trailing) { SettingsBackButton() } }
            }
            if !subtitle.isEmpty {
                Text(subtitle).font(Typography.machine(12)).foregroundStyle(tint)
                    .lineLimit(1).frame(maxWidth: .infinity)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
    }

    // MARK: Root: the machine card and suggestions (proposal B)

    /// What the machine is called: the saved nickname when there is one, else the host.
    private var machineName: String { guestMachineLabel.isEmpty ? host : guestMachineLabel }

    /// "Connected · 14 agents". The machine count and reach are the Federation footer's.
    private var machineCardStatus: String {
        var parts = [connected ? "Connected" : "Disconnected"]
        parts.append("\(agents.count) agent\(agents.count == 1 ? "" : "s")")
        return parts.joined(separator: " · ")
    }

    /// "herdr 0.9.3 · 4c1e9a2": the daemon's own version and commit (distinct from the app
    /// version in the footer), once `server.staged_update` has answered — nil on a daemon too
    /// old to report it. The version is static across commits, so the sha names the build.
    private var machineVersionLine: String? {
        if let running = stagedUpdate?.runningVersion {
            return stagedUpdate?.runningSha.map { "herdr \(running) · \($0)" } ?? "herdr \(running)"
        }
        return serverUpdate?.runningVersion.map { "herdr \($0)" }
    }

    /// The avatar disc look (`AgentIdentity`) for a machine: `agentGradient.default` and the
    /// name's first letter, never an empty disc.
    private func machineDisc(size: CGFloat) -> some View {
        let first = machineName.trimmingCharacters(in: .whitespaces).prefix(1).uppercased()
        return Text(first.isEmpty ? "?" : first)
            .font(Typography.app(size * 0.43, .bold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(AgentIdentity.gradient(for: nil)))
            .accessibilityHidden(true)
    }

    /// The connected machine leads the root, like the Apple Account card: the 60 pt disc,
    /// the name, its connection and herd, and the daemon build. It opens Machines (the
    /// iPad sidebar fills it `surfaceRaised` while Machines is the detail).
    private var machineCard: some View {
        let title = DesignTokens.Text.MachineCardTitle.self
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.group)
        return pageLink(.machines) {
            HStack(spacing: 14) {
                machineDisc(size: DesignTokens.Size.machineCardAvatar)
                VStack(alignment: .leading, spacing: 0) {
                    Text(machineName)
                        .font(Typography.app(title.size, title.weight)).foregroundStyle(Palette.text)
                        .lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 6) {
                        if !connected { StatusDot(.died) }
                        Text(machineCardStatus)
                            .font(Typography.app(15)).foregroundStyle(Palette.textDim)
                            .lineLimit(1)
                    }
                    if let machineVersionLine {
                        Text(machineVersionLine)
                            .font(Typography.machine(DesignTokens.Text.CardSubtitle.size))
                            .foregroundStyle(Palette.textFaint).lineLimit(1)
                            .padding(.top, 2)
                    }
                }
                Spacer(minLength: 8)
                rowChevron
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            .background(isSelected(.machines) ? Palette.surfaceRaised : Palette.surface, in: shape)
            .contentShape(shape)
        }
        // Read as the page it opens, then the machine: "Machines, mac-mini, Connected · …".
        .accessibilityLabel(Text("Machines, \(machineName), \(machineCardStatus)"))
        .accessibilityIdentifier("settings-machine-card")
        .padding(.horizontal, DesignTokens.Space.screenInset)
    }

    /// The guest variant's top card: the shared agent where the machine card sits, opening
    /// Shared with you (the share's details, this phone's key and Leave).
    private func guestShareCard(_ guest: GuestSettingsShare) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.group)
        let access = guest.access
        return pageLink(.sharedWithYou) {
            HStack(spacing: 14) {
                GuestShareCardLabel(access: access)
                Spacer(minLength: 8)
                rowChevron
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            .background(isSelected(.sharedWithYou) ? Palette.surfaceRaised : Palette.surface, in: shape)
            .contentShape(shape)
        }
        .accessibilityLabel(Text("Shared with you, \(access.displayTitle), shared by \(access.ownerName), \(access.machineLabel)"))
        .accessibilityIdentifier("guest-settings-agent-card")
        .padding(.horizontal, DesignTokens.Space.screenInset)
    }

    /// The guest variant's Your own machine: one row back to the machine list, where this
    /// phone pairs its computer or adds an SSH host. Accounts, Shared and
    /// Notifications need a machine of your own, so a guest has none of them.
    @ViewBuilder
    private func ownMachineGroup(_ guest: GuestSettingsShare) -> some View {
        if let connect = guest.onConnectOwnMachine {
            rootGroup("YOUR OWN MACHINE") {
                actionGlyphRow("Connect your own machine", systemImage: "plus.circle", connect)
                    .accessibilityIdentifier("guest-settings-connect-own-machine")
            }
        }
    }

    /// Apple-style suggestions under the card, only while something waits: the herdr update
    /// (amber count) and an exhausted account (red count), each opening the page that acts
    /// on it. Replaces At a glance's update and exhausted lines.
    @ViewBuilder
    private var suggestionsGroup: some View {
        let exhausted = exhaustedAccounts
        if daemonUpdateAvailable || !exhausted.isEmpty {
            VStack(spacing: 0) {
                if daemonUpdateAvailable {
                    suggestionRow(.machines, title: updateSuggestionTitle, subtitle: updateSuggestionSubtitle,
                                  systemImage: "arrow.down.circle", count: 1, tint: Palette.waiting,
                                  identifier: "settings-suggestion-update")
                    if !exhausted.isEmpty { glyphDivider }
                }
                if let first = exhausted.first {
                    suggestionRow(.accounts,
                                  title: exhausted.count == 1 ? first.label : "\(exhausted.count) accounts are exhausted",
                                  subtitle: exhausted.count == 1
                                      ? "Exhausted. Its agents can move to another account."
                                      : "Their agents can move to another account.",
                                  systemImage: SettingsSection.accounts.icon, count: exhausted.count,
                                  tint: Palette.died, identifier: "settings-suggestion-exhausted")
                }
            }
            .settingsGroup()
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.top, 20)
        }
    }

    /// One suggestion: a glyph row with a count badge. Its texts are one element, so the
    /// account named here is not a second "Claude Pro (personal)" beside the Accounts page.
    private func suggestionRow(
        _ section: SettingsSection, title: String, subtitle: String?, systemImage: String,
        count: Int, tint: Color, identifier: String
    ) -> some View {
        pageLink(section) {
            glyphRow(title, systemImage: systemImage, subtitle: subtitle) {
                CountPill(count: count, fill: tint)
                rowChevron
            }
            .accessibilityElement(children: .combine)
        }
        .accessibilityIdentifier(identifier)
    }

    /// The update suggestion's title: the herdr update card's state (the same cases the tab's
    /// "1" counts).
    private var updateSuggestionTitle: String {
        switch serverUpdate?.card {
        case .available(_, let new, _, _, _, _)?: return "Update herdr to \(new)"
        case .restartPending(let new, _)?: return "herdr \(new) finishes on next restart"
        case .failed?: return "herdr update needs attention"
        case .tooOld?: return "herdr needs a one-time update"
        default: return "Update herdr"
        }
    }

    /// Why the update matters, in the card's own words: "Folders and avatars need it".
    private var updateSuggestionSubtitle: String? {
        switch serverUpdate?.card {
        case .available(_, _, let missing, _, _, _)?:
            return missing.isEmpty
                ? "A newer herdr is ready for \(machineName)"
                : "\(ServerUpdateCardView.sentence(missing)) need\(missing.count == 1 ? "s" : "") it"
        case .restartPending?: return "Restarting herdr closes terminals. Your layout comes back."
        case .failed?: return "Open Machines for the update status and next steps."
        case .tooOld?: return "This version can't update itself from the app."
        default: return nil
        }
    }

    // MARK: Root groups (proposal B)

    /// Your herd: Accounts, Shared and Notifications with their live values. The
    /// machine card is the fourth (Machines).
    private var herdGroup: some View {
        rootGroup("YOUR HERD") {
            pageRow(.accounts, value: accounts.isEmpty ? "None" : "\(accounts.count)")
            glyphDivider
            pageRow(.sharedAccess, value: sharedAccessValue)
            glyphDivider
            pageRow(.aiApps, value: "")
                .accessibilityIdentifier("settings-ai-apps")
            glyphDivider
            pageRow(.notifications, value: notifyManageValue, valueTint: notifyManageTint)
        }
    }

    /// "1 person" / "2 unopened links" for the Shared row; the page header keeps the full
    /// "N people · N agents · N unopened links" summary.
    private var sharedAccessValue: String { guestAccess.summaryParts.first ?? guestAccess.summary }

    /// Preferences: Text size opens its page; instant typing and omp chat are inline menu
    /// pickers and script in previews an inline switch, each with its footer as the subtitle.
    private var preferencesGroup: some View {
        rootGroup("PREFERENCES") {
            pageRow(.textSize, value: "\(Int((uiFontScale * 100).rounded()))% · \(String(format: "%g", settingsTerminalFontSize.wrappedValue)) pt")
            glyphDivider
            pageRow(.voice, value: voicePreferences.configuration.summaryLabel)
                .accessibilityIdentifier("settings-voice")
            glyphDivider
            glyphRow("Instant typing", systemImage: "keyboard",
                     subtitle: "Shows keystrokes before the server replies.") {
                SettingsMenuPicker("Instant typing", identifier: "settings-instant-typing",
                                   selection: $predictiveEcho, fallback: PredictiveEchoSetting.defaultValue,
                                   choices: [(label: "Auto", value: PredictionEngine.Mode.auto.rawValue),
                                             (label: "Always", value: PredictionEngine.Mode.always.rawValue),
                                             (label: "Off", value: PredictionEngine.Mode.off.rawValue)])
            }
            if !ordinaryHerdr {
                glyphDivider
                // "Agents open in": Chat (default), Topics or Terminal (#481). The page's switch
                // overrides it per agent for the session; an agent without topics opens Topics as Chat.
                glyphRow("Agents open in", systemImage: "bubble.left.and.bubble.right",
                         subtitle: "Agents without a chat transcript open in the terminal.") {
                    SettingsMenuPicker("Agents open in", identifier: "settings-omp-opens-in",
                                       selection: $ompOpensIn, fallback: ChatPreference.defaultValue,
                                       choices: [(label: "Topics", value: ChatPreference.topics),
                                                 (label: "Chat", value: ChatPreference.chat),
                                                 (label: "Terminal", value: ChatPreference.terminal)])
                }
                glyphDivider
                showDetailsRow
                glyphDivider
                foldAgentMessagesRow
                glyphDivider
                previewsRow
                glyphDivider
                includeGuestPromptsRow
            }
        }
    }

    /// Help: the gestures tutorial, the typing-latency page and the issue tracker.
    private var helpGroup: some View {
        rootGroup("HELP") {
            actionGlyphRow("Gestures", systemImage: "hand.draw") {
                showGestures = true
            }
            glyphDivider
            // Typing latency measures the owner's machines; a guest has none.
            if guest == nil {
                pageRow(.typingLatency)
                glyphDivider
            }
            linkGlyphRow("Report a bug or request a feature", systemImage: "exclamationmark.bubble",
                         url: URL(string: "https://github.com/themartianapp/herdrup/issues")!)
        }
    }

    /// About: the tip jar (only once StoreKit has products, so it is invisible before the
    /// App Store Connect products exist), the community, the legal pages, the source and the
    /// anonymous usage-count switch.
    private var aboutGroup: some View {
        rootGroup("ABOUT") {
            if hasTipProducts {
                pageRow(.support)
                glyphDivider
            }
            discordRow
            glyphDivider
            linkGlyphRow("Privacy Policy", systemImage: "lock.shield",
                         url: URL(string: "https://herdrup.app/legal/privacy")!)
            glyphDivider
            linkGlyphRow("Terms of Service", systemImage: "doc.text",
                         url: URL(string: "https://herdrup.app/legal/terms")!)
            glyphDivider
            linkGlyphRow("Open source on GitHub", systemImage: "chevron.left.forwardslash.chevron.right",
                         url: URL(string: "https://github.com/themartianapp/herdrup")!)
            glyphDivider
            usageCountRow
        }
    }

    /// The anonymous daily usage ping's switch, on by default; it also gates the crash reports
    /// (`CrashReportsLaunch`). Off stops the pings, deletes the install ID and any queued crash
    /// reports at once; on again makes a new ID. A toggle drawn like `groupedToggleRow`'s, the
    /// whole row the tap target.
    ///
    /// The subtitle must wrap to no more lines than the pre-crash-reports one ("Once a day: a
    /// random ID, the app version and the platform. …"): the whole ABOUT group has to fit the
    /// iPad 11 sidebar at once (DesktopSettingsReferenceShots.testSettingsAboutIndexReference).
    /// Measured with Geist 14 widths, this copy wraps to as many or fewer lines from 100 to 260 pt.
    private var usageCountRow: some View {
        Button {
            shareUsageCount.toggle()
            UsagePing.setEnabled(shareUsageCount, in: .standard)
            CrashReportsLaunch.usageCountSwitched(on: shareUsageCount)
        } label: {
            glyphRow("Share anonymous usage", systemImage: "chart.bar",
                     subtitle: "Daily usage, first steps like connecting, and crash reports. No names or content.") {
                SwitchTrack(isOn: shareUsageCount)
            }
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(shareUsageCount ? "on" : "off"))
        .accessibilityIdentifier("settings-usage-count")
    }

    private var hasTipProducts: Bool {
        if case .loaded(let products) = tipStore.loadState { return !products.isEmpty }
        return false
    }

    // MARK: Root row anatomy (proposal B)

    /// A titled root group: the micro-label header (x = 32, 22 pt above, 8 below), then the
    /// rows in one `settingsGroup`, inset 16.
    private func rootGroup<Rows: View>(_ title: String, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(Typography.microLabel).tracking(DesignTokens.Text.MicroLabel.tracking)
                .foregroundStyle(Palette.textFaint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 32).padding(.top, 22).padding(.bottom, 8)
            VStack(spacing: 0) { rows() }
                .settingsGroup()
                .padding(.horizontal, DesignTokens.Space.screenInset)
        }
    }

    /// B's one row anatomy: today's `richActionRow` 24 pt glyph column, 12 pt to a Geist 17
    /// label with an optional Geist 14 textDim subtitle that wraps, then the trailing value
    /// or control. Min 52 pt; the group separates rows from x = 52 (`glyphDivider`).
    private func glyphRow<Glyph: View, Trailing: View>(
        _ label: String, subtitle: String? = nil, selected: Bool = false,
        @ViewBuilder glyph: () -> Glyph, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 12) {
            glyph()
                .foregroundStyle(Palette.textDim)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(label).font(Typography.app(17)).foregroundStyle(Palette.text)
                if let subtitle {
                    Text(subtitle).font(Typography.app(14)).foregroundStyle(Palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 11)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .background(selected ? Palette.surfaceRaised : Color.clear)
        .contentShape(Rectangle())
    }

    /// A glyph row led by an SF Symbol.
    private func glyphRow<Trailing: View>(
        _ label: String, systemImage: String, subtitle: String? = nil, selected: Bool = false,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        glyphRow(label, subtitle: subtitle, selected: selected, glyph: {
            Image(systemName: systemImage).font(.system(size: 18))
        }, trailing: trailing)
    }

    /// The separator between glyph rows, from x = 52 (16 inset + 24 glyph + 12 gap).
    private var glyphDivider: some View {
        Rectangle().fill(Palette.hairlineQuiet).frame(height: 1).padding(.leading, 52)
    }

    /// The page-row chevron (textFaint). The iPad sidebar draws none: its selection says it.
    @ViewBuilder private var rowChevron: some View {
        if sidebarSelection == nil {
            Image(systemName: "chevron.right")
                .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Palette.textFaint)
        }
    }

    /// The leaving-the-app mark on an outbound link row.
    private var externalGlyph: some View {
        Image(systemName: "arrow.up.right")
            .font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.textFaint)
    }

    private func isSelected(_ section: SettingsSection) -> Bool {
        sidebarSelection?.wrappedValue == section
    }

    /// A row that opens a page: a `NavigationLink` on iPhone; on the iPad sidebar a button
    /// that selects the detail column's page.
    @ViewBuilder
    private func pageLink<Label: View>(_ section: SettingsSection, @ViewBuilder label: () -> Label) -> some View {
        let content = label()
        if let sidebarSelection {
            Button { sidebarSelection.wrappedValue = section } label: { content }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityAddTraits(sidebarSelection.wrappedValue == section ? .isSelected : [])
        } else {
            NavigationLink(value: section) { content }
                .buttonStyle(.plain)
        }
    }

    /// A page row: the section's glyph and label, an optional live value, the chevron.
    private func pageRow(
        _ section: SettingsSection, value: String = "", valueTint: Color = Palette.textDim
    ) -> some View {
        pageLink(section) {
            glyphRow(section.label, systemImage: section.icon, selected: isSelected(section)) {
                if !value.isEmpty {
                    Text(value).font(Typography.app(15)).monospacedDigit()
                        .foregroundStyle(valueTint).lineLimit(1)
                }
                rowChevron
            }
        }
    }

    /// A glyph row that acts in place (Gestures opens its sheet).
    private func actionGlyphRow(
        _ label: String, systemImage: String, subtitle: String? = nil, _ action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            glyphRow(label, systemImage: systemImage, subtitle: subtitle) { rowChevron }
        }
        .buttonStyle(.plain)
    }

    /// A glyph row that opens an external URL in the system browser.
    private func linkGlyphRow(_ label: String, systemImage: String, url: URL) -> some View {
        Button { openURL(url) } label: {
            glyphRow(label, systemImage: systemImage) { externalGlyph }
        }
        .buttonStyle(.plain)
    }


    // MARK: Index summaries (computed from live state)

    /// The federation peers, derived from the injected agents (the same source the
    /// Machines detail's `federationSection` uses).
    private var machinePeers: [PeerSummary] { PeerSummary.peerSummaries(from: agents) }

    /// This box + its federated peers.
    private var machineCount: Int { machinePeers.count + 1 }

    /// Aggregate reachability across the peers, worst case wins — a word + its colour.
    private var machinesReachability: (text: String, color: Color) {
        let offline = machinePeers.filter { $0.reachability == .offline }.count
        if offline > 0 { return ("\(offline) offline", Palette.textDim) }
        if machinePeers.contains(where: { $0.reachability == .degraded }) {
            return ("some slow", Palette.waiting)
        }
        return ("all reachable", Palette.done)
    }

    private var exhaustedAccounts: [CredentialAccount] { accounts.filter { !$0.active } }

    /// "N subscriptions · M exhausted" — the Accounts detail-header subtitle (amber when
    /// any is exhausted).
    private var accountsHeaderSubtitle: String {
        guard !accounts.isEmpty else { return "None configured yet" }
        let n = accounts.count
        var text = "\(n) subscription\(n == 1 ? "" : "s")"
        let exhausted = exhaustedAccounts.count
        if exhausted > 0 { text += " · \(exhausted) exhausted" }
        return text
    }
    private var accountsHeaderTint: Color { exhaustedAccounts.isEmpty ? Palette.textFaint : Palette.waiting }

    private var notifyOnCount: Int { [notifyNeedsInput, notifyDies, notifyFinishes, notifyGram].filter { $0 }.count }

    /// iOS is blocking the alerts the user asked for (at least one on, permission denied).
    private var notifyBlocked: Bool { anyNotifyOn && notifyAuth == .denied }

    /// "N of 4 alerts on" — the Notifications detail-header subtitle.
    private var notifyHeaderSubtitle: String { "\(notifyOnCount) of 4 alerts on" }

    /// "N on · blocked" (amber) when iOS is blocking, else "N of 4".
    private var notifyManageValue: String {
        notifyBlocked ? "\(notifyOnCount) on · blocked" : "\(notifyOnCount) of 4"
    }
    private var notifyManageTint: Color { notifyBlocked ? Palette.waiting : Palette.textDim }

    // The shared small centred title. This is a sheet or a tab, not a nav push: only a
    // modal presentation gets the close button, and swipe-down also dismisses it.
    private var header: some View {
        SectionTopBar(title: "Settings") {
            if case .owner(let client) = mode, let promptLog, let promptLogOpener {
                PromptLogToolbarButton(
                    store: promptLog,
                    client: client,
                    opener: promptLogOpener,
                    inSectionBar: true,
                    identifier: "settings-prompt-log-button"
                )
            }
            if let onClose {
                SectionBarButton(icon: "xmark", label: "Close", action: onClose)
            }
        }
    }

    /// The Machines hero: the 88 pt disc, 12 pt to the name (Geist 24/700), the connection
    /// with its dot, and the daemon build in Plex 12. The Connection status row it replaces
    /// said the same.
    private var machineHero: some View {
        let title = DesignTokens.Text.MachineHeroTitle.self
        return VStack(spacing: 0) {
            machineDisc(size: 88)
            Text(machineName)
                .font(Typography.app(title.size, title.weight)).foregroundStyle(Palette.text)
                .lineLimit(1).truncationMode(.middle)
                .padding(.top, 12)
            HStack(spacing: 6) {
                StatusDot(connected ? .done : .died)
                Text(connected ? "Connected" : "Disconnected")
                    .font(Typography.app(15)).foregroundStyle(Palette.textDim)
            }
            .padding(.top, 2)
            if let machineVersionLine {
                Text(machineVersionLine)
                    .font(Typography.machine(DesignTokens.Text.CardSubtitle.size))
                    .foregroundStyle(Palette.textFaint)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 6)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings-machine-hero")
    }

    /// Machines › Connection: the trouble actions, beside the machine they act on. Reconnect
    /// is withheld (with its reason) while a host key is rejected.
    private var connectionSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionLabel("CONNECTION")
            VStack(spacing: 0) {
                groupedActionRow("Reconnect now", enabled: canReconnect,
                                 note: "verify the host key first") { onReconnect() }
                rowDivider
                groupedActionRow(copied ? "Copied ✓" : "Copy diagnostics") { copyDiagnostics() }
                    .animation(AppMotion.fade(reduceMotion: reduceMotion), value: copied)
            }
            .settingsGroup()
            .padding(.horizontal, DesignTokens.Space.screenInset)
        }
        // After a herdr update the hero names the new build. Here, not on the body's long
        // modifier chain, which is at the type checker's limit.
        .onChange(of: serverUpdate?.completedUpdates ?? 0) { _, _ in
            Task { stagedUpdate = try? await ownerClient?.stagedUpdate() }
        }
    }

    /// One quiet line in Machines offering the HerdrUp version of herdr as an extra when
    /// connected to ordinary `herdrdev/herdr`. Never alters anything on the host; tapping
    /// opens the existing install link.
    private var ordinaryHerdrExtraLine: some View {
        Link(destination: InstallInstructionsLink.url) {
            HStack(spacing: DesignTokens.Space.stackMedium) {
                Text("Want Chat, Gram, and push? Get the HerdrUp version of herdr")
                    .font(Typography.app(13))
                    .foregroundStyle(Palette.textDim)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: DesignTokens.Space.stackMedium)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.brand)
            }
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.top, DesignTokens.Space.stackLarge)
        }
        .accessibilityIdentifier("settings-ordinary-herdr-link")
    }

    /// The herd's reach under Federation: "2 machines · 14 agents · some slow".
    private var federationFooter: some View {
        let reach = machinesReachability
        return HStack(spacing: 0) {
            Text("\(machineCount) machine\(machineCount == 1 ? "" : "s") · \(agents.count) agent\(agents.count == 1 ? "" : "s") · ")
                .foregroundStyle(Palette.textFaint)
            Text(reach.text).foregroundStyle(reach.color)
        }
        .font(Typography.app(13))
        .padding(.horizontal, 32).padding(.top, 8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings-federation-reach")
    }

    /// True when the herdr update card asks for something (the same cases the tab badge counts).
    private var daemonUpdateAvailable: Bool {
        serverUpdate?.card.badgeKey != nil
    }

    /// Saved machine profiles include ones not yet opted into federation. The
    /// agent-derived list remains the fallback for older Herdr servers.
    @ViewBuilder
    private var federationSection: some View {
        let peers = PeerSummary.peerSummaries(from: agents)
        let machines = savedMachines ?? []
        let extraPeers = peers.filter { peer in
            !machines.contains { $0.profileID == peer.alias }
        }
        VStack(alignment: .leading, spacing: 0) {
            sectionLabel("FEDERATION")
            // One group, as proposal B draws it: the machines, then "How to add a machine".
            VStack(spacing: 0) {
                if machines.isEmpty && extraPeers.isEmpty {
                    // A failed read is not "none": the note below says it.
                    if savedMachinesFailure == nil {
                        federationEmpty
                        rowDivider
                    }
                } else {
                    ForEach(Array(machines.enumerated()), id: \.element.id) { index, machine in
                        savedMachineRow(machine, peer: peers.first { $0.alias == machine.profileID })
                        if index < machines.count - 1 || !extraPeers.isEmpty { rowDivider }
                    }
                    ForEach(Array(extraPeers.enumerated()), id: \.element.id) { index, peer in
                        peerRow(peer)
                        if index < extraPeers.count - 1 { rowDivider }
                    }
                    rowDivider
                }
                actionGlyphRow("How to add a machine", systemImage: "plus.circle") {
                    showFederationSetup = true
                }
            }
            .settingsGroup()
            .padding(.horizontal, DesignTokens.Space.screenInset)
            if let savedMachinesFailure {
                Text(savedMachinesFailure.text)
                    .font(Typography.app(DesignTokens.Text.CardSubtitle.size, DesignTokens.Text.CardSubtitle.weight))
                    .foregroundStyle(Palette.waiting)
                    .padding(.horizontal, DesignTokens.Space.screenInset + DesignTokens.Space.rowTrail)
                    .padding(.top, DesignTokens.Space.stackMedium)
            }
        }
    }

    private func changeFederation(_ machine: SavedMachineStatus, enabled: Bool) async {
        guard case .owner(let client) = mode else { return }
        federationBusyID = machine.profileID
        defer { federationBusyID = nil }
        do {
            try await client.setMachineFederation(profileID: machine.profileID, enabled: enabled)
        } catch {
            federationError = "Change failed: \(error)"
            return
        }
        await reloadMachines(afterChange: true)
    }

    private func savedMachineRow(_ machine: SavedMachineStatus, peer: PeerSummary?) -> some View {
        let state: String
        if machine.savedState == "disabled" {
            state = "Disabled"
        } else if machine.savedState == "coordinator_disabled" {
            state = "Coordinator off"
        } else if machine.hasFederationPolicy {
            state = machine.federationReachability ?? "Connecting"
        } else {
            state = "Not federated"
        }
        var detail = state
        if let peer {
            detail += " · \(peer.agentCount) agent\(peer.agentCount == 1 ? "" : "s")"
        }
        if machine.stale { detail += " (stale)" }
        return HStack(spacing: 12) {
            ZStack {
                Circle().fill(AgentIdentity.gradient(for: machine.displayLabel))
                    .frame(width: 40, height: 40)
                Text(AgentIdentity.glyph(for: machine.displayLabel))
                    .font(Typography.app(18, .bold)).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(machine.displayLabel)
                    .font(Typography.app(15, .semibold)).foregroundStyle(Palette.text).lineLimit(1)
                Text(detail)
                    .font(Typography.app(13)).foregroundStyle(Palette.textDim)
            }
            Spacer(minLength: 8)
            if let peer { peerBadge(peer.reachability) }
            if federationBusyID == machine.profileID {
                Spinner(label: "Updating")
            } else {
                Button(machine.hasFederationPolicy ? "Unfederate" : "Federate") {
                    if machine.hasFederationPolicy {
                        Task { await changeFederation(machine, enabled: false) }
                    } else {
                        pendingFederate = machine
                    }
                }
                .font(Typography.app(13, .semibold))
                .disabled(federationBusyID != nil || (machine.savedState == "disabled" && !machine.hasFederationPolicy))
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    /// Local-only: no agent carries a machineID, so there are no remote peers yet.
    /// Explainer copy in the section body rather than a bare empty card.
    private var federationEmpty: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No saved machines yet.")
                .font(Typography.app(13)).foregroundStyle(Palette.textDim)
            Text("Save an SSH machine on your home box, then opt it into federation here.")
                .font(Typography.app(13)).foregroundStyle(Palette.textFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18).padding(.vertical, 14)
    }

    /// One peer: an identity disc keyed on the alias (the same circle, gradient and glyph
    /// agent cards use), the alias, an "N agent(s)" line, and a reachability badge.
    private func peerRow(_ peer: PeerSummary) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(AgentIdentity.gradient(for: peer.alias))
                    .frame(width: 40, height: 40)
                Text(AgentIdentity.glyph(for: peer.alias))
                    .font(Typography.app(18, .bold)).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(peer.displayName)
                    .font(Typography.app(15, .semibold)).foregroundStyle(Palette.text).lineLimit(1)
                Text("\(peer.agentCount) agent\(peer.agentCount == 1 ? "" : "s")")
                    .font(Typography.app(13)).foregroundStyle(Palette.textDim)
            }
            Spacer(minLength: 8)
            peerBadge(peer.reachability)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    /// The peer's aggregate reachability as a badge. Offline reuses the agent list's
    /// quiet `wifi.slash` square (faint ink — offline is quiet, not the stopped-red
    /// alarm); degraded is an amber dot, reachable a quiet green dot.
    @ViewBuilder
    private func peerBadge(_ reachability: PeerReachability) -> some View {
        switch reachability {
        case .offline:
            Image(systemName: "wifi.slash")
                .font(.system(size: 11, weight: .bold)).foregroundStyle(Palette.textDim)
                .frame(width: 26, height: 26)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Palette.textDim.opacity(0.55), lineWidth: 1.5))
                .accessibilityLabel(Text("offline"))
        case .degraded:
            StatusDot(.waiting, label: "degraded")
        case .reachable:
            StatusDot(.done, label: "reachable")
        }
    }

    // MARK: Accounts (credential subscriptions)

    /// The credential accounts (subscriptions) configured on the home box — one row
    /// per account with its kind identity, status, and usage. Mirrors
    /// `federationSection`: a section label, a rounded/stroked card of `accountRow`s
    /// (or an empty explainer), and a trailing "How accounts work" info row. Accounts
    /// are set up on the box, so there is no in-app add flow — the info row explains.
    @ViewBuilder
    private var accountsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionLabel("ACCOUNTS")
            if accounts.isEmpty {
                accountsEmpty
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                        accountRow(account)
                            // Items only write state; never rebuilt while open (see
                            // StableContextMenu.swift).
                            .stableContextMenu {
                                // Bulk swap: move every same-kind agent onto this
                                // account at once (e.g. an exhausted Claude → the
                                // spare). Shown only when there are agents to move.
                                if agents.contains(where: { $0.agent == account.kind }) {
                                    StableMenuItem("Use for all \(account.kind.capitalized) agents",
                                                   systemImage: "arrow.left.arrow.right") {
                                        bulkSwapTarget = account
                                    }
                                }
                                // Sign in / out of the account from the app — runs
                                // claude's own auth flow pinned to this account's
                                // config-home (claude only for now; needs config_dir).
                                if account.kind == "claude", account.configDir != nil {
                                    StableMenuItem("Log in", systemImage: "person.crop.circle.badge.plus") {
                                        loginAccount = account
                                    }
                                    StableMenuItem("Log out", systemImage: "rectangle.portrait.and.arrow.right",
                                                   role: .destructive) {
                                        logoutAccount = account
                                    }
                                }
                                // Remove the account from the list entirely (any kind) —
                                // drops it from config.toml; the config-home + creds stay,
                                // so it can be re-added. For clearing out junk/duplicate
                                // entries.
                                StableMenuItem("Remove account", systemImage: "trash", role: .destructive) {
                                    removeAccount = account
                                }
                            }
                        if index < accounts.count - 1 { rowDivider }
                    }
                }
                .settingsGroup()
                .padding(.horizontal, 16).padding(.top, 10)
            }
            richActionRow("Add account", systemImage: "plus.circle") {
                showAddAccount = true
            }
            richActionRow("How to set up accounts", systemImage: "questionmark.circle") {
                showAccountsSetup = true
            }
        }
    }

    /// No accounts reported (an older daemon, or none configured).
    private var accountsEmpty: some View {
        Text("No accounts configured.")
            .font(Typography.app(13)).foregroundStyle(Palette.textDim)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.vertical, 14)
            .settingsGroup()
            .padding(.horizontal, 16).padding(.top, 10)
    }

    /// One account: an identity chip keyed on the KIND (the same gradient+glyph the
    /// agent cards use, so an account reads as the same family as the agents that run
    /// on it), the label as title, a "kind · plan" subtitle, and a trailing usage +
    /// status view. Mirrors `peerRow`.
    private func accountRow(_ account: CredentialAccount) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(AgentIdentity.gradient(for: account.kind))
                    .frame(width: 40, height: 40)
                Text(AgentIdentity.glyph(for: account.kind))
                    .font(Typography.app(18, .bold)).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(account.label)
                    .font(Typography.app(15, .semibold)).foregroundStyle(Palette.text).lineLimit(1)
                Text(accountSubtitle(account))
                    .font(Typography.app(13)).foregroundStyle(Palette.textDim).lineLimit(1)
                if let email = account.email, !email.isEmpty {
                    Text(email)
                        .font(Typography.machine(11)).foregroundStyle(Palette.textFaint).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            accountTrailing(account)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    /// "kind" or "kind · plan" — the plan/tier name folds into the subtitle so the
    /// trailing view can stay the meter+status. Nothing extra when usage is absent.
    private func accountSubtitle(_ account: CredentialAccount) -> String {
        var parts: [String] = [account.kind]
        if let plan = account.usage?.plan ?? account.usage?.tier, !plan.isEmpty {
            parts.append(plan)
        }
        return parts.joined(separator: " · ")
    }

    /// The trailing status/usage cluster: the usage meter(s) when a percent is
    /// reported, then the status indicator — a green dot when active, a red
    /// "exhausted" pill when not (colour = meaning, like the agent status badges).
    @ViewBuilder
    private func accountTrailing(_ account: CredentialAccount) -> some View {
        // One meter per reported rate-limit window (the #144 live-usage render): loop
        // `effectiveWindows` — the real `windows` list, or a pair synthesized from the
        // older flat fields — skipping any window without a percent. Handles 0
        // (tier-only / no usage), 1, or many windows gracefully.
        let windows = (account.usage?.effectiveWindows ?? []).filter { $0.usedPercent != nil }
        // STACKED, not side by side, and the pill never wraps.
        //
        // The status sat BESIDE the meters in an HStack, and an exhausted account that
        // also reports usage — the common case, since hitting 100% is what exhausts it —
        // demanded meter width plus pill width on one line. Two things broke, both
        // visible in the owner's screenshot: `Text("exhausted")` has no line limit, so
        // under that pressure it wrapped to one letter per line and grew a ~9-line tall
        // red capsule that doubled the row height; and the width it took left the label
        // column so narrow that "Claude Pro (personal)" truncated to "C…".
        //
        // Putting the status under the meters removes the competition, and
        // `fixedSize` + `lineLimit(1)` mean the pill keeps its intrinsic width whatever
        // the row does. An active account's dot is small enough that stacking it costs
        // nothing.
        VStack(alignment: .trailing, spacing: 6) {
            if !windows.isEmpty {
                ForEach(windows) { window in
                    usageMeter(window, live: account.usage?.source == "live")
                }
            }
            if account.active {
                StatusDot(.done, label: "active")
            } else {
                HStack(spacing: 5) {
                    StatusDot(.died)
                    Text("exhausted").foregroundStyle(Palette.text)
                }
                .font(Typography.app(11, .semibold))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(Palette.surfaceRaised))
                .overlay(Capsule().stroke(Palette.hairline, lineWidth: 1))
            }
        }
    }

    /// A tiny usage bar + "NN% · <label>" readout for ONE window, coloured by the
    /// green→amber→red headroom ramp (colour = meaning). Appends a compact reset hint
    /// (today → time, else weekday) when the window carries `resetsAt`, and prefixes a
    /// subtle freshness dot when the snapshot is `source == "live"`.
    private func usageMeter(_ window: UsageWindow, live: Bool) -> some View {
        let clamped = max(0.0, min(100.0, window.usedPercent ?? 0))
        let fill = CGFloat(max(2.0, 34.0 * clamped / 100.0))
        return HStack(spacing: 6) {
            if live {
                StatusDot(.done, label: "live")
            }
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.hairline).frame(width: 34, height: 4)
                Capsule().fill(usageColor(clamped)).frame(width: fill, height: 4)
            }
            // SPLIT, so the degradation is chosen rather than emergent.
            //
            // Two earlier shapes were both wrong. `fixedSize()` on the whole readout made
            // the meter rigid and squeezed the account label to ~70pt on a 393pt phone.
            // Making the whole readout flexible then let it absorb the entire deficit and
            // truncate the WINDOW LABEL — "42% · 5…" and "68% · w…" — so two stacked
            // meters could not be told apart, which is worse than a short name.
            //
            // The percent and window label are the meter's meaning and stay rigid; they
            // are short and bounded ("100% · weekly" is the widest). The reset hint is
            // the only genuinely optional token, so it is the one that truncates, and it
            // does so before the account label because the label column no longer holds
            // a blanket priority.
            Text(usageEssential(window, percent: clamped))
                .font(Typography.machine(11)).foregroundStyle(Palette.textDim)
                .fixedSize()
            if let hint = resetHint(window.resetsAt) {
                Text("· \(hint)")
                    .font(Typography.machine(11)).foregroundStyle(Palette.textDim)
                    .lineLimit(1)
            }
        }
        // ONE element carrying the WHOLE reading. Splitting the readout for layout must
        // not split it for VoiceOver, and the hint may be visually truncated — so the
        // spoken label is the full string, plus liveness, which was previously a separate
        // "live" element on the dot.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(
            usageMeterLabel(window, percent: clamped) + (live ? " · live" : "")))
        // A read-only readout, declared as such. Without this trait the merged container
        // carries a label but no type, so it is not exposed as a static text — and the
        // receipt asserting the window label survived queries `staticTexts`, which the
        // merge above had silently emptied of the child Texts that used to carry it.
        .accessibilityAddTraits(.isStaticText)
    }

    /// The meter's MEANING: "NN% · <window>". Rigid in the layout, because a meter whose
    /// window label truncated to "w…" cannot be distinguished from the one stacked above
    /// it. Widest real value is "100% · weekly".
    private func usageEssential(_ window: UsageWindow, percent: Double) -> String {
        "\(Int(percent.rounded()))% · \(window.label)"
    }

    /// "NN% · <label>" plus a compact reset token when present, e.g. "42% · 5h · 2h left"
    /// or "68% · weekly · Aug 31". Still used for the accessibility value, which must
    /// carry the whole reading even when the hint is visually truncated.
    private func usageMeterLabel(_ window: UsageWindow, percent: Double) -> String {
        var text = "\(Int(percent.rounded()))% · \(window.label)"
        if let hint = resetHint(window.resetsAt) { text += " · \(hint)" }
        return text
    }

    /// The reset token for a usage window: "2h left" when the reset is near, "Aug 31"
    /// when it is further out. Nil when absent or unparseable, so the meter shows no
    /// token rather than a wrong one.
    ///
    /// Both the parsing and the wording live in `HerdrKit.usageResetLabel` so they can be
    /// tested without a view. This previously parsed ISO-8601 inline and produced nothing
    /// at all against a live server, which sends epoch seconds.
    private func resetHint(_ raw: String?) -> String? {
        usageResetLabel(resetsAt: raw)
    }

    /// Usage colour by headroom: comfortable green, amber once it tightens. The cap itself is
    /// the readout and the account's "exhausted" pill (a `died` dot), never a red bar.
    private func usageColor(_ percent: Double) -> Color {
        percent < 75 ? Palette.done : Palette.waiting
    }

    private var notifySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionLabel("NOTIFY ME WHEN")
            // One bordered card holds the four toggles AND the honest status row, so
            // the group reads as a single feature rather than four stray rows plus a
            // shrinking-violet footnote.
            VStack(spacing: 0) {
                groupedToggleRow("An agent needs input", $notifyNeedsInput)
                rowDivider
                groupedToggleRow("An agent dies", $notifyDies)
                rowDivider
                finishesRow
                rowDivider
                groupedToggleRow("A gram message arrives", $notifyGram)
                if let fix = notifyPermissionFix {
                    rowDivider
                    notifyPermissionRow(fix)
                }
                rowDivider
                pushMachineRow
            }
            .settingsGroup()
            .padding(.horizontal, 16).padding(.top, 10)
        }
    }

    /// The "An agent finishes" choice, read from and written to its two stored switches.
    private var finishNotifications: Binding<FinishNotifications> {
        Binding(
            get: { FinishNotifications(notifies: notifyFinishes, mineOnly: notifyFinishesMineOnly) },
            set: { choice in
                notifyFinishesMineOnly = choice.mineOnly
                notifyFinishes = choice.notifies
            })
    }

    /// "An agent finishes": Off / Only my requests / Always (owner decision 2026-11-06). Only
    /// my requests skips turns started by gitmoot, scripts, other agents and guests; a machine
    /// whose herdr does not tell them apart pushes every finished turn, which the row says.
    private var finishesRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("An agent finishes").font(Typography.app(17)).foregroundStyle(Palette.text)
                Spacer()
                // Every case is a choice, so the stored value is always one of them: no fallback.
                SettingsMenuPicker("An agent finishes", identifier: "settings-notify-finishes",
                                   selection: finishNotifications,
                                   choices: FinishNotifications.allCases.map { (label: $0.label, value: $0) })
            }
            if finishNotifications.wrappedValue == .mine, turnOriginSupported == false {
                Text("Alerts for every agent until you update Herdr.")
                    .font(Typography.app(12)).foregroundStyle(Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings-notify-finishes-fallback")
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 8)
        .frame(minHeight: 52)
    }

    /// Starts at the 18 pt leading inset every Settings row uses (#357), so it lines up
    /// with the first thing in each row: the label, or the status dot / icon chip of the
    /// glance and notify-callout rows.
    private var rowDivider: some View {
        Rectangle().fill(Palette.hairlineQuiet).frame(height: 1).padding(.leading, 18)
    }

    /// A toggle row WITHOUT its own border — the group around it supplies one border for
    /// all of them. #357: a standard switch (on-tint brand) replaces the ON/OFF word; the
    /// whole row stays the tap target, so tapping the label still flips it.
    private func groupedToggleRow(_ label: String, _ value: Binding<Bool>) -> some View {
        Button { value.wrappedValue.toggle() } label: {
            HStack {
                Text(label).font(Typography.app(17)).foregroundStyle(Palette.text)
                Spacer()
                SwitchTrack(isOn: value.wrappedValue)
            }
            .padding(.horizontal, 18).padding(.vertical, 8)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(value.wrappedValue ? "on" : "off"))
    }

    /// One status callout in the notify card: an icon chip, a title, a short explanation, and
    /// an optional action. Shared by the iOS-permission row and the machine row.
    private func notifyCallout<Action: View>(
        icon: String, tint: Color, title: String, body: String?,
        @ViewBuilder action: () -> Action
    ) -> some View {
        HStack(alignment: body == nil ? .center : .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Palette.surfaceRaised))
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(Typography.app(13, .semibold)).foregroundStyle(Palette.textDim)
                if let body {
                    Text(body)
                        .font(Typography.app(12)).foregroundStyle(Palette.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                action()
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .accessibilityElement(children: .contain)
    }

    /// The SYSTEM notification permission, shown only when it needs fixing: if it's off (never
    /// asked, or denied), the toggles alone deliver nothing, so this offers the fix — a prompt
    /// (notDetermined) or a jump to iOS Settings (denied) — instead of failing silently.
    @ViewBuilder
    private func notifyPermissionRow(_ fix: NotifyPermissionFix) -> some View {
        switch fix {
        case .needAllow:
            notifyCallout(
                icon: "bell", tint: Palette.textDim, title: "Turn on notifications",
                body: nil
            ) {
                Button("Allow notifications") { requestNotifications() }
                    .font(Typography.app(13, .semibold)).foregroundStyle(Palette.text)
                    .padding(.top, 2)
            }
        case .denied:
            notifyCallout(
                icon: "bell.slash", tint: Palette.waiting, title: "Notifications are off",
                body: "herdrup can't send these alerts until you allow notifications in iOS Settings."
            ) {
                Button("Open Settings") { openIOSSettings() }
                    .font(Typography.app(13, .semibold)).foregroundStyle(Palette.text)
                    .padding(.top, 2)
            }
        }
    }

    /// Whether the connected machine can actually send push, from its `notifications.status`.
    /// The iOS permission above and this are independent: both must hold for an alert to arrive.
    private var pushMachineRow: some View {
        let (icon, tint, title, body) = pushMachineCopy
        return notifyCallout(icon: icon, tint: tint, title: title, body: body) { EmptyView() }
            .accessibilityIdentifier("settings-push-machine")
    }

    private var pushMachineCopy: (String, Color, String, String?) {
        switch pushAvailability {
        case nil:
            return ("bell", Palette.textFaint, "Checking…", nil)
        case .unreachable:
            return ("bell", Palette.textFaint, "Couldn't check this machine",
                    "Herdr didn't answer. Reopen Settings to check again.")
        case .daemonTooOld:
            return ("arrow.down.circle", Palette.waiting, "Update Herdr on this machine to get notifications",
                    "This version of Herdr can't send notifications to your iPhone.")
        case .status(let status):
            switch status.state {
            case .relayReady, .directReady:
                return ("bell.badge", Palette.done, "Notifications are on", nil)
            case .unconfigured where status.mode == "direct":
                return ("bell.slash", Palette.waiting, "This machine can't send notifications yet",
                        "Herdr is set to push directly but has no Apple push key. Set push.mode to \"auto\" in Herdr's config to use the HerdrUp relay.")
            case .unconfigured:
                return ("bell.slash", Palette.waiting, "This machine can't send notifications yet",
                        "This iPhone hasn't joined the HerdrUp push relay yet. Allow notifications, then reopen HerdrUp while connected.")
            case .off:
                return ("bell.slash", Palette.textDim, "Notifications are turned off in Herdr on this machine",
                        "Set push.mode to \"auto\" in Herdr's config on this machine to turn them on.")
            case .unsupported:
                return ("bell.slash", Palette.waiting, "This machine can't send notifications",
                        "Herdr is running without its server here. Start Herdr normally to get notifications.")
            }
        }
    }

    /// Ask the connected machine whether it can push. On appear and on foreground, so a config
    /// change or a fresh relay enrollment shows up without reconnecting.
    private func refreshPushAvailability() async {
        guard case .owner(let client) = mode else { return }
        pushAvailability = await client.pushAvailability()
        turnOriginSupported = await client.advertisesTurnOrigin()
    }

    /// At least one alert category is on. A permission FIX is only surfaced when this is
    /// true — if every toggle is off the system permission is moot, so we neither prompt
    /// nor point to Settings (matching AppDelegate.requestAuthorizationIfWanted's gating).
    private var anyNotifyOn: Bool { notifyNeedsInput || notifyDies || notifyFinishes || notifyGram }

    private enum NotifyPermissionFix { case needAllow, denied }
    private var notifyPermissionFix: NotifyPermissionFix? {
        guard anyNotifyOn else { return nil }
        switch notifyAuth {
        case .notDetermined: return .needAllow
        case .denied: return .denied
        default: return nil
        }
    }

    private func refreshNotifyAuth() {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            DispatchQueue.main.async {
                notifyAuth = s.authorizationStatus
                guard [.authorized, .provisional, .ephemeral].contains(s.authorizationStatus) else { return }
                // Never register during a buildbox screenshot / XCUITest run — mirrors
                // AppDelegate's guard so an authorized test device can't register while the
                // Settings screen merely renders. ScreenshotMock is DEBUG-only, so is the guard.
                #if DEBUG
                guard ScreenshotMock.mode == nil else { return }
                #endif
                UsagePingLaunch.firstStep(.pushAllowed)
                // (Re)register for APNs so a token actually issues — e.g. the user just
                // enabled notifications in iOS Settings. registerForRemoteNotifications is
                // idempotent, so refreshing repeatedly is harmless.
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    private func requestNotifications() {
        // Same test-mode guard as AppDelegate.requestAuthorizationIfWanted: never prompt
        // or register during a screenshot / XCUITest run.
        #if DEBUG
        guard ScreenshotMock.mode == nil else { return }
        #endif
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async {
                if granted {
                    UsagePingLaunch.firstStep(.pushAllowed)
                    UIApplication.shared.registerForRemoteNotifications()
                }
                refreshNotifyAuth()
            }
        }
    }

    private func openIOSSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }

    /// The UI text-size multiplier (same UserDefaults key RootView applies to
    /// `Typography.scale`). Writing it here re-renders the whole app at the new
    /// size — the terminal is unaffected (it has its own font control below).
    @AppStorage("ui.fontScale") private var uiFontScale: Double = 1.0
    /// Instant typing (`PredictionEngine.Mode` raw value); every open terminal reads the
    /// same key, so a change applies to the next key typed.
    @AppStorage(PredictiveEchoSetting.key) private var predictiveEcho = PredictiveEchoSetting.defaultValue
    @AppStorage(ChatPreference.key) private var ompOpensIn = ChatPreference.defaultValue
    @AppStorage(ChatPreference.showDetailsKey) private var showDetails = ChatPreference.defaultShowDetails
    @AppStorage(ChatPreference.foldAgentMessagesKey) private var foldAgentMessages = ChatPreference.defaultFoldAgentMessages

    /// The terminal font size (points), the same app-wide pref the per-agent ⋯ menu
    /// and ⌘± drive. Writing it here live-updates any open terminal (LiveTerminalView
    /// applies the new size in place via its own `@AppStorage` observer).
    @AppStorage("terminal.fontSize") private var terminalFontSize: Double = 12.5
    /// A guest's own terminal text size, the one their shared panes show (`GuestPaneView`).
    @AppStorage(GuestTerminalSize.storageKey) private var guestTerminalFontSize = GuestTerminalSize.defaultPoints
    /// What Settings' Terminal text shows and steps: in guest mode the guest's own size, so
    /// it changes the shared pane and never the owner's `terminal.fontSize` (#735).
    private var settingsTerminalFontSize: Binding<Double> {
        guest != nil ? $guestTerminalFontSize : $terminalFontSize
    }
    /// Whether a RECEIVED html/svg preview may run script. OFF by default — see
    /// `previewsRow` and `HtmlWebView`.
    @AppStorage(WebViewPolicy.javaScriptDefaultsKey) private var previewJavaScript = false
    @AppStorage(PromptLogPreference.includeGuestsKey) private var includeGuestPrompts = false

    private var showDetailsRow: some View {
        Button { showDetails.toggle() } label: {
            glyphRow("Show details",
                     systemImage: "list.bullet",
                     subtitle: "Show every step, command and path in chat.") {
                SwitchTrack(isOn: showDetails)
            }
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(showDetails ? "on" : "off"))
        .accessibilityIdentifier("settings-show-details")
    }

    private var foldAgentMessagesRow: some View {
        Button { foldAgentMessages.toggle() } label: {
            glyphRow("Fold agent messages",
                     systemImage: "text.bubble",
                     subtitle: "Show messages between agents as one line until you open it.") {
                SwitchTrack(isOn: foldAgentMessages)
            }
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(foldAgentMessages ? "on" : "off"))
        .accessibilityIdentifier("settings-fold-agent-messages")
    }

    private var includeGuestPromptsRow: some View {
        Button { includeGuestPrompts.toggle() } label: {
            glyphRow("Include guest prompts",
                     systemImage: "person.2") {
                SwitchTrack(isOn: includeGuestPrompts)
            }
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(includeGuestPrompts ? "on" : "off"))
        .accessibilityIdentifier("settings-prompt-log-include-guests")
    }

    /// "Run JavaScript in previews" — the one switch that loosens how a RECEIVED html/svg attachment
    /// is rendered. Off by default and stated plainly, because the document is written
    /// by whoever sent it: script stays off unless the reader turns it on for this
    /// device. The row under the switch has to be accurate about what stays true, and
    /// what does not: remote loads and navigation are still blocked, but a script can
    /// signal that the file was opened by a route no URL rule sees.
    private var previewsRow: some View {
        Button { previewJavaScript.toggle() } label: {
            glyphRow("Run JavaScript in previews",
                     systemImage: previewJavaScript ? "exclamationmark.triangle" : "chevron.left.forwardslash.chevron.right",
                     subtitle: previewJavaScript
                         ? "On: scripts in a previewed file will run. A file written to do so could signal that you opened it."
                         : nil) {
                SwitchTrack(isOn: previewJavaScript)
            }
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(previewJavaScript ? "on" : "off"))
        .accessibilityIdentifier("settings-preview-javascript")
    }

    /// The two text-size controls — app chrome scale + terminal font — on the Preferences ›
    /// Text size page, the same on every layout. Both live
    /// here so the setting reads the same on every layout.
    @ViewBuilder
    private var appearanceControls: some View {
        // App chrome (Typography.scale), 90–140%.
        textSizeControl(
            caption: "App text — lists, menus & settings",
            value: "\(Int((uiFontScale * 100).rounded()))%",
            preview: {
                Text("The quick brown fox")
                    .font(Typography.app(15))
                    .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: uiFontScale)
            },
            canDecrease: uiFontScale > 0.9, onDecrease: { stepFontScale(-0.1) },
            canReset: uiFontScale != 1.0, onReset: {
                guard uiFontScale != 1.0 else { return }
                uiFontScale = 1.0
                AppHaptics.selection()
            },
            canIncrease: uiFontScale < 1.4, onIncrease: { stepFontScale(0.1) },
            identifier: "settings-app-font"
        )
        // Terminal font (`settingsTerminalFontSize`: the owner's or a guest's own), 9–24 pt.
        // Uses the real point size directly (independent of `Typography.scale`) so stepping
        // Terminal text visibly resizes the preview to match `LiveTerminalView`.
        let terminalFont = settingsTerminalFontSize
        textSizeControl(
            caption: "Terminal text — agent output",
            value: "\(String(format: "%g", terminalFont.wrappedValue)) pt",
            preview: {
                Text("~ $ herdr")
                    .font(.custom(Typography.plexMonoName(.regular), fixedSize: CGFloat(terminalFont.wrappedValue)))
                    .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: terminalFont.wrappedValue)
            },
            canDecrease: terminalFont.wrappedValue > 9, onDecrease: { stepTerminalFont(-1) },
            canReset: terminalFont.wrappedValue != 12.5, onReset: {
                guard terminalFont.wrappedValue != 12.5 else { return }
                terminalFont.wrappedValue = 12.5
                AppHaptics.selection()
            },
            canIncrease: terminalFont.wrappedValue < 24, onIncrease: { stepTerminalFont(1) },
            identifier: "settings-terminal-font"
        )
    }

    /// One labelled text-size control: a caption, a preview + current value, and the
    /// A−/Reset/A+ button row — the card style the appearance section has always used.
    /// `identifier` names the value (`-value`) and the buttons (`-decrease`, `-reset`, `-increase`).
    private func textSizeControl<P: View>(
        caption: String,
        value: String,
        @ViewBuilder preview: () -> P,
        canDecrease: Bool, onDecrease: @escaping () -> Void,
        canReset: Bool, onReset: @escaping () -> Void,
        canIncrease: Bool, onIncrease: @escaping () -> Void,
        identifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(caption)
                .font(Typography.app(12, .semibold)).foregroundStyle(Palette.textFaint)
            VStack(spacing: 0) {
                HStack {
                    preview().foregroundStyle(Palette.text).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(value)
                        .font(Typography.machine(13, .bold)).foregroundStyle(Palette.textDim)
                        .monospacedDigit()
                        .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                        .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: value)
                        .accessibilityIdentifier("\(identifier)-value")
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
                rowDivider
                HStack(spacing: 10) {
                    textSizeButton("A\u{2212}", enabled: canDecrease, onDecrease)
                        .accessibilityIdentifier("\(identifier)-decrease")
                    textSizeButton("Reset", enabled: canReset, onReset)
                        .accessibilityIdentifier("\(identifier)-reset")
                    textSizeButton("A+", enabled: canIncrease, onIncrease)
                        .accessibilityIdentifier("\(identifier)-increase")
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
            }
            .settingsGroup()
        }
        .padding(.horizontal, 16).padding(.top, 10)
    }

    /// Step the UI scale by `delta`, rounded to 0.1 and clamped to [0.9, 1.4].
    private func stepFontScale(_ delta: Double) {
        let next = min(1.4, max(0.9, ((uiFontScale + delta) * 10).rounded() / 10))
        guard next != uiFontScale else { return }
        uiFontScale = next
        AppHaptics.selection()
    }

    /// Step the terminal font by `delta` points, clamped to [9, 24] — matches the
    /// per-agent ⋯ menu and ⌘± controls.
    private func stepTerminalFont(_ delta: Double) {
        let font = settingsTerminalFontSize
        let next = min(24, max(9, font.wrappedValue + delta))
        guard next != font.wrappedValue else { return }
        font.wrappedValue = next
        AppHaptics.selection()
    }

    /// #357: A− / Reset / A+ as three equal round buttons, 38 pt tall, `surfaceRaised`;
    /// a disabled step is dimmed rather than hidden so the row never changes shape.
    private func textSizeButton(_ title: String, enabled: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Typography.app(15, .semibold))
                .foregroundStyle(enabled ? Palette.text : Palette.textFaint)
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(Capsule().fill(Palette.surfaceRaised.opacity(enabled ? 1 : 0.5)))
                .contentShape(Capsule())
        }
        .buttonStyle(ComposerQuickKeyButtonStyle())
        .hoverEffect(.highlight)
        .disabled(!enabled)
    }

    // MARK: Typing latency (Help → Typing latency)

    /// Key-to-screen numbers from `TypingLatencyRecorder`, one block per machine and
    /// network, with the report the owner pastes back. Refreshed every second while open
    /// so it follows typing done in a terminal behind it (iPad).
    private func typingLatencyDetail(showBack: Bool) -> some View {
        detailScaffold(title: "Typing latency", subtitle: "Typing, sending and opening chats",
                       showBack: showBack) {
            Text("Type normally in a terminal, then come back here.")
                .font(Typography.app(13)).foregroundStyle(Palette.textDim)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 34).padding(.top, 14)
            if latencyReports.isEmpty {
                Text("No typing measured yet.")
                    .font(Typography.app(15)).foregroundStyle(Palette.textFaint)
                    .settingsRowShell()
                    .padding(.horizontal, 16).padding(.top, 10)
            }
            ForEach(latencyReports) { report in
                sectionLabel("\(report.host) · \(report.network)".uppercased())
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(report.plainLines(), id: \.self) { line in
                        Text(line).font(Typography.app(15)).foregroundStyle(Palette.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .settingsRowShell()
                .padding(.horizontal, 16).padding(.top, 10)
            }
            sectionLabel("WAITING")
            if waitTimesReport.isEmpty {
                Text("No waits measured yet.")
                    .font(Typography.app(15)).foregroundStyle(Palette.textFaint)
                    .settingsRowShell()
                    .padding(.horizontal, 16).padding(.top, 10)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(waitTimesReport.plainLines(), id: \.self) { line in
                        Text(line).font(Typography.app(15)).foregroundStyle(Palette.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .settingsRowShell()
                .padding(.horizontal, 16).padding(.top, 10)
            }
            sectionLabel("REPORT")
            actionRow(latencyCopied ? "Copied ✓" : "Copy report") { copyLatencyReport() }
                .animation(AppMotion.fade(reduceMotion: reduceMotion), value: latencyCopied)
            actionRow("Reset") {
                TypingLatencyRecorder.shared.reset()
                WaitTimesRecorder.shared.reset()
                latencyReports = TypingLatencyRecorder.shared.report()
                waitTimesReport = WaitTimesRecorder.shared.report()
            }
        }
        .task {
            while !Task.isCancelled {
                latencyReports = TypingLatencyRecorder.shared.report()
                waitTimesReport = WaitTimesRecorder.shared.report()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func copyLatencyReport() {
        let info = Bundle.main.infoDictionary
        let typing = TypingLatencyRecorder.shared.reportText(
            appVersion: info?["CFBundleShortVersionString"] as? String,
            build: info?["CFBundleVersion"] as? String)
        UIPasteboard.general.string = typing + "\n\n" + WaitTimesRecorder.shared.reportText()
        latencyCopied = true
        AppHaptics.notification(.success)
        Task { try? await Task.sleep(nanoseconds: 2_000_000_000); latencyCopied = false }
    }

    /// The tip jar (StoreKit 2). Renders ONLY when products are loaded — `.idle`,
    /// `.loading`, and `.unavailable` all render nothing, so the section is simply
    /// absent before the App Store Connect products exist or when offline.
    @ViewBuilder
    private var supportSection: some View {
        if case .loaded(let products) = tipStore.loadState, !products.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel("SUPPORT THE PROJECT")
                VStack(spacing: 0) {
                    ForEach(Array(products.enumerated()), id: \.element.id) { index, product in
                        tipRow(product)
                        if index < products.count - 1 { rowDivider }
                    }
                }
                .settingsGroup()
                .padding(.horizontal, 16).padding(.top, 10)
                supportFeedback
            }
        }
    }

    @ViewBuilder
    private var supportFeedback: some View {
        switch tipStore.purchaseState {
        case .thankYou:
            Text("Thank you, it means a lot.")
                .font(Typography.app(12, .medium)).foregroundStyle(Palette.done)
                .padding(.horizontal, 20).padding(.top, 8)
        case .failed(let message):
            FieldErrorLine(message)
                .padding(.horizontal, 20).padding(.top, 8)
        case .idle, .purchasing:
            EmptyView()
        }
    }

    private func tipRow(_ product: Product) -> some View {
        Button { Task { await tipStore.purchase(product) } } label: {
            HStack(spacing: 12) {
                Image(systemName: tipGlyph(for: product.id))
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.textDim)
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Palette.surfaceRaised))
                Text(product.displayName.isEmpty ? tipFallbackName(product.id) : product.displayName)
                    .font(Typography.app(15)).foregroundStyle(Palette.text)
                Spacer()
                if isPurchasing(product) {
                    Spinner(label: "Purchasing").foregroundStyle(Palette.textDim)
                } else {
                    Text(product.displayPrice)
                        .font(Typography.machine(13, .semibold)).foregroundStyle(Palette.text)
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
        }
        .buttonStyle(.plain)
        .disabled(isPurchasing(product))
    }

    private func isPurchasing(_ product: Product) -> Bool {
        if case .purchasing(let id) = tipStore.purchaseState { return id == product.id }
        return false
    }

    private func tipGlyph(for id: String) -> String {
        if id == TipStore.coffeeID { return "cup.and.saucer.fill" }
        if id == TipStore.lunchID { return "fork.knife" }
        return "wineglass.fill"
    }

    private func tipFallbackName(_ id: String) -> String {
        if id == TipStore.coffeeID { return "Coffee" }
        if id == TipStore.lunchID { return "Lunch" }
        return "Dinner"
    }

    /// The root's footer: "herdrup mobile <version> (<build>)". Version + build come from the
    /// bundle (MARKETING_VERSION / CFBundleVersion), so they track the shipped build, not a
    /// hardcoded string.
    private var versionFooter: some View {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"
        return Text("herdrup mobile \(short) (\(build))")
            .font(Typography.machine(12)).foregroundStyle(Palette.textFaint)
            .frame(maxWidth: .infinity)
            .padding(.top, 28)
    }

    /// A page's section header: `text.microLabel` caps at x = 32, 22 pt above and 8 below
    /// (proposal B's group headers, the same as the root's).
    private func sectionLabel(_ text: String) -> some View {
        Text(text).font(Typography.microLabel).tracking(DesignTokens.Text.MicroLabel.tracking)
            .foregroundStyle(Palette.textFaint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 32).padding(.top, 22).padding(.bottom, 8)
    }

    /// An action row (proposal B): a brand Geist 17/600 label and no chevron, since it acts
    /// in place; a disabled one dims and says why.
    private func actionRow(_ label: String, enabled: Bool = true, note: String? = nil, _ action: @escaping () -> Void) -> some View {
        groupedActionRow(label, enabled: enabled, note: note, action)
            .settingsGroup()
            .padding(.horizontal, 16).padding(.top, 10)
    }

    /// `actionRow`'s row on its own, for a group holding several (Machines › Connection).
    private func groupedActionRow(_ label: String, enabled: Bool = true, note: String? = nil, _ action: @escaping () -> Void) -> some View {
        Button { if enabled { action() } } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(Typography.app(17, .semibold)).foregroundStyle(enabled ? Palette.brand : Palette.textFaint)
                        .contentTransition(AppMotion.allowed ? .opacity : .identity)
                    if !enabled, let note {
                        Text(note).font(Typography.app(11)).foregroundStyle(Palette.textFaint)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    /// An icon-led row with an ALWAYS-visible subtitle (unlike `actionRow`, whose
    /// `note` shows only when disabled). Used for Gestures and, via `linkRow`, the
    /// outbound Privacy/Terms links.
    private func richActionRow(
        _ label: String, systemImage: String, subtitle: String? = nil,
        trailingGlyph: String = "chevron.right", _ action: @escaping () -> Void
    ) -> some View {
        richActionRow(label, subtitle: subtitle, trailingGlyph: trailingGlyph, action: action) {
            Image(systemName: systemImage).font(.system(size: 15, weight: .semibold))
        }
    }

    /// The same row with its leading glyph supplied by the caller.
    ///
    /// Every row here uses an SF Symbol except Discord, which has no SF Symbol and draws
    /// Discord's own asset from an imageset instead. That row also opts out of the chip's
    /// tint, because its mark has to stay in Discord's colour — see `discordRow`.
    ///
    /// The chip is `accessibilityHidden`: the row's own label is the accessible name, and
    /// a decorative mark adds nothing to it.
    private func richActionRow<Leading: View>(
        _ label: String, subtitle: String? = nil,
        trailingGlyph: String = "chevron.right",
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                // #357: a plain 24 pt glyph in textDim, no tile.
                leading()
                    .foregroundStyle(Palette.textDim)
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(Typography.app(17)).foregroundStyle(Palette.text)
                    if let subtitle {
                        Text(subtitle).font(Typography.app(13)).foregroundStyle(Palette.textDim)
                    }
                }
                Spacer()
                Image(systemName: trailingGlyph)
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.textFaint)
            }
            .settingsRowShell()
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16).padding(.top, 10)
    }

    /// The community invite, with Discord's official symbol.
    ///
    /// The mark is `Shared/Assets.xcassets/DiscordMark.imageset`, downscaled from
    /// `Discord-Symbol-Blurple.png` in Discord's own brand kit
    /// (`cdn.discordapp.com/assets/content/a736b959…zip`, `Discord_Symbol_Color/`) — their
    /// file, their blurple, not a redraw. The three scales are 33x25, 66x50 and 99x75,
    /// which are exact reductions of the 528x400 source, so no scale distorts the mark.
    /// Provenance, what was done to the file, and the trademark position are recorded in
    /// `NOTICE-Discord-Brand.txt` at the repository root — root deliberately, because
    /// `Shared/` is a sources path and a stray text file there can end up copied into the
    /// bundle as a resource.
    ///
    /// An earlier version drew `fa-discord` from the bundled Nerd Fonts subset instead.
    /// That was withdrawn on the trademark question, not the licence one: Font Awesome
    /// Free ships under CC BY 4.0 with attribution already in the bundle, but CC BY
    /// grants no trademark rights, and the row was tinting a third-party redraw grey.
    private var discordRow: some View {
        Button { openURL(Self.discordInvite) } label: {
            glyphRow("Join the Discord", glyph: {
            // DISCORD'S OWN ASSET, IN DISCORD'S OWN COLOUR, and both halves are the point.
            //
            // This was a Font Awesome redraw taken from the bundled Nerd Fonts subset,
            // tinted `Palette.textDim` grey to match the rows around it. The licence side
            // of that was clean (CC BY 4.0, attribution shipped), but CC BY grants no
            // TRADEMARK rights, and Discord's brand policy asks for the official mark in
            // an approved colour. Owner's decision was the official asset.
            //
            // `.renderingMode(.original)` is load-bearing: without it the chip's
            // `foregroundStyle(Palette.textDim)` from `richActionRow` would tint blurple
            // to grey and put us back in the same place. This is the one icon in Settings
            // that is deliberately NOT monochrome.
            //
            // Sized by WIDTH with `scaledToFit`: the mark is 1.32:1, so a square frame
            // would either letterbox it or distort it, and the 30x30 chip is square.
            Image("DiscordMark")
                .renderingMode(.original)
                .resizable()
                .scaledToFit()
                .frame(width: 18)
            }, trailing: { externalGlyph })
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings-discord")
    }

    /// The invite. A raw code rather than a vanity URL. The previous code, TTFRHFyDXf,
    /// was believed never to expire but did (#302). This one was checked on 2026-09-28
    /// with Discord's invite API: `expires_at` is null. Nothing in the app or in CI can
    /// detect a dead invite, and correcting one needs an App Store release, so re-check
    /// it before each release; if it is ever rotated, prefer a vanity URL.
    private static let discordInvite = URL(string: "https://discord.gg/pq7qj4dDqt")!

    private func copyDiagnostics() {
        // Host + app version only — never anything sensitive (no key, ever).
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        UIPasteboard.general.string = "herdr-ios \(version), host \(host)"
        AppHaptics.notification(.success)
        withAnimation(AppMotion.fade(reduceMotion: reduceMotion)) { copied = true }
        // Revert the confirmation so a second copy gives feedback.
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            withAnimation(AppMotion.fade(reduceMotion: reduceMotion)) { copied = false }
        }
    }
}

/// A single-field rename form (agent name or terminal label), styled like `SavePromptSheet`.
/// `normalize` coerces the input to the target's grammar — identity for a free-form terminal label,
/// `AgentName.normalize` for an agent. It applies to the TRIMMED input, so what's shown as "saved as"
/// is exactly what's sent. The preview line appears only when normalization changes the input (the
/// agent case), so the user isn't surprised by "Build Logs" → "build-logs". Owns its own field state.
struct RenameSheet: View {
    let title: String
    let fieldLabel: String
    let placeholder: String
    let current: String
    let footnote: String
    let normalize: (String) -> String
    var onSave: (String) -> Void

    @State private var value: String
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(title: String, fieldLabel: String, placeholder: String, current: String, footnote: String,
         normalize: @escaping (String) -> String, onSave: @escaping (String) -> Void) {
        self.title = title
        self.fieldLabel = fieldLabel
        self.placeholder = placeholder
        self.current = current
        self.footnote = footnote
        self.normalize = normalize
        self.onSave = onSave
        _value = State(initialValue: current)
    }

    private var trimmed: String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var effective: String { normalize(trimmed) }
    private var canSave: Bool { !trimmed.isEmpty && !effective.isEmpty }
    private var showPreview: Bool { canSave && effective != trimmed }

    var body: some View {
        NavigationStack {
            ZStack {
                Palette.ground.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
                        FormField(fieldLabel, hint: footnote) {
                            TextField(placeholder, text: $value)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .focused($focused)
                                .submitLabel(.done)
                                .onSubmit { if canSave { onSave(effective); dismiss() } }
                                .herdrField(focused: focused)
                        }
                        if showPreview {
                            Text("Will be saved as \(effective)")
                                .font(Typography.machine(12)).foregroundStyle(Palette.textDim)
                        }
                        Button("Save") { onSave(effective); dismiss() }
                            .buttonStyle(.capsule(.filled, .large, fullWidth: true))
                            .disabled(!canSave).padding(.top, 6)
                    }
                    .padding(20)
                    // iPad: a form-width dialog, not a full-width page (`Size.dialog`).
                    .frame(maxWidth: DesignTokens.Size.dialog)
                    .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.foregroundStyle(Palette.textDim)
                }
            }
            .onAppear { focused = true }
        }
    }
}

/// Caps a column at a readable width and centers it. On a wide canvas (iPad /
/// macOS) an edge-to-edge single column of cards drifts far past a comfortable
/// measure; capping then re-expanding centers the capped column in the available
/// space. On iPhone (narrower than the cap) it is inert — the inner cap never
/// binds, so the layout is unchanged.
struct ReadableColumn: ViewModifier {
    let cap: CGFloat
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: cap)
            .frame(maxWidth: .infinity)
    }
}

/// The kit's row shell: transparent fill, a 1px hairline border, and the tap
/// shape confined to the card (so the outer gutter/gap is not a tap target).
private extension View {
    func rowShell() -> some View {
        self
            .padding(.horizontal, 16).padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.hairline, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 12))
    }

    /// `rowShell` for a Settings row (#357): a single-row group, min 52 pt, drawn without
    /// the outline like every Settings group since proposal B (#572).
    func settingsRowShell() -> some View {
        self
            .padding(.horizontal, 18).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .settingsGroup()
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.group))
    }
}

extension View {
    /// Center + cap a column at a comfortable reading width on wide canvases;
    /// inert on iPhone (narrower than `cap`). See `ReadableColumn`. Module-wide so the
    /// connect screen, Settings and Gram's feed share one definition.
    func readableColumn(_ cap: CGFloat = 560) -> some View {
        modifier(ReadableColumn(cap: cap))
    }

    /// One inset group (#357 "HerdrUp voice"): `surface`, radius 18, clipping its rows. The
    /// connect screen passes `outline: true` to keep the 1 pt `hairlineQuiet` outline; Settings
    /// (proposal B, #572) drops the stroke.
    func settingsGroup(outline: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.group)
        return self
            .background(Palette.surface)
            .clipShape(shape)
            .overlay { if outline { shape.stroke(Palette.hairlineQuiet, lineWidth: 1) } }
    }
}

#if DEBUG
/// A root redraw isn't a new connection. Disconnecting removes this view, so
/// reconnecting still starts a fresh mock session.
private struct ListScreenshotHarness: View {
    @State var client: HerdrClient
    let onDisconnect: () -> Void

    var body: some View {
        TerminalHomeView(client: client, onDisconnect: onDisconnect,
                         onTrustHostKey: { _ in false }, livePaneIDs: MockWireFixtures.demoLivePaneIDs)
    }
}

/// Gram screenshot/UI-test harness (`HERDR_SCREENSHOT_MOCK=gram`). `GramView`'s Inbox/Saved
/// selection is a binding owned by the host (on regular width the selector lives in the app's
/// split-view sidebar), and `mockView` is a function that cannot hold `@State` — so this holds
/// it, exactly as `PagingTestHarness` holds the pane slots for its harness.
struct GramScreenshotHarness: View {
    @State private var client = HerdrClient(transport: MockTransport())
    @State private var showingSaved = false

    var body: some View {
        // The machine label is the one the design's sample conversation names for local
        // senders ("vetrina · mac-studio"); a live session gets it from its connection.
        GramView(client: client, showingSaved: $showingSaved)
            .environment(\.guestMachineLabel, "mac-studio")
    }
}

/// Swipe-between-agents receipt harness (`HERDR_SCREENSHOT_MOCK=paging`). Holds three agents
/// in the REAL `PaneKeepAliveContainer`, mirroring `TerminalHomeView`'s open/navigate, so an
/// XCUITest swipe pages the front pane and the header heading changes. No LRU eviction here —
/// three panes stay mounted so swipe-back is a proven warm hit.
struct PagingTestHarness: View {
    let client: HerdrClient
    @State private var slots: [PaneSlot]
    @State private var frontID: String?

    init(client: HerdrClient) {
        self.client = client
        let sibs = [
            MockTransport.pagingAgent(kind: "ALFA", pane: "pg:a"),
            MockTransport.pagingAgent(kind: "BRAVO", pane: "pg:b"),
            MockTransport.pagingAgent(kind: "CHARLIE", pane: "pg:c"),
        ]
        _slots = State(initialValue: [PaneSlot(paneID: "pg:a", title: "ALFA", agent: sibs[0],
                                               initialReply: "", siblings: sibs)])
        _frontID = State(initialValue: "pg:a")
    }

    var body: some View {
        PaneKeepAliveContainer(
            client: client, slots: slots, frontID: frontID,
            isPresented: true,
            onClose: { frontID = nil },
            onNavigate: { slot, delta in navigate(from: slot, delta: delta) })
    }

    private func open(_ slot: PaneSlot) {
        if let i = slots.firstIndex(where: { $0.paneID == slot.paneID }) {
            let existing = slots.remove(at: i); slots.append(existing)
        } else {
            slots.append(slot)
        }
        frontID = slot.paneID
    }

    private func navigate(from slot: PaneSlot, delta: Int) {
        guard let i = slot.siblings.firstIndex(where: { $0.paneID == frontID }),
              slot.siblings.indices.contains(i + delta) else { return }
        let next = slot.siblings[i + delta]
        open(PaneSlot(paneID: next.paneID, title: next.displayName, agent: next,
                      initialReply: "", siblings: slot.siblings))
    }
}

/// Renders the received-document viewer over a file that tries to REWRITE ITSELF with
/// script, so a UI receipt can read the rendered text and see whether the Settings
/// switch let it run. Reads the same `@AppStorage` key `GramView` reads and passes it
/// to the same view, so the receipt covers the shipping wiring rather than a stand-in.
struct HtmlPreviewHarness: View {
    @AppStorage(WebViewPolicy.javaScriptDefaultsKey) private var previewJavaScript = false

    /// The paragraph says the safe thing; the script replaces it. Whichever sentence
    /// the webview ends up showing IS the answer, and it is plain DOM text, which
    /// XCUITest reads out of the web view. The `srcdoc` frame does the same inside a
    /// frame: with script on, the receipt shows an inline frame renders and runs it.
    private static let document = """
    <!doctype html><meta charset="utf-8">
    <body style="font:17px -apple-system;padding:24px">
    <p id="out">script did not run</p>
    <p id="secure">secure context unknown</p>
    <script>document.getElementById("out").textContent = "script ran";
    document.getElementById("secure").textContent = "secure context " + self.isSecureContext;</script>
    <iframe style="border:1px solid;width:100%;height:80px" srcdoc="<p id='f' style='font:17px -apple-system'>frame script did not run</p><script>document.getElementById('f').textContent = 'frame script ran';</script>"></iframe>
    </body>
    """

    var body: some View {
        HtmlWebView(html: Self.document, allowsJavaScript: previewJavaScript)
            .ignoresSafeArea(edges: .bottom)
    }
}

/// DEBUG-only screenshot and UI-test mode: renders the app's views from MockTransport and
/// the other mocks below — no connection, no key, so the buildbox can screenshot them
/// SAFELY (the app otherwise launches to the empty ConnectView). Enable by launching with
/// env `HERDR_SCREENSHOT_MOCK=<mode>` (one of the names `mode` parses; anything else is
/// `list`), or the `-herdrScreenshotMock` launch argument, which also gives `list`.
enum ScreenshotMock {
    case onboarding, pairingGuidance, list, rosterStress, pane, settings, scroll, ccscroll, busyScroll, paging, backfill, keyframeHistory, keyframeHistoryRead, historyPaging, gram, resize, control, htmlPreview, widgets, ordinaryHerdr, fileViewers
    case guestAccept, guest, guestPane, guestPaused, guestBlocked, guestOldHost
    // A guest's machine with several shared agents, one of them unavailable.
    case guestMachine
    // Guest access, owner side: the pane with its share sheet, and Settings → Shared
    // (alone, and inside the home shell with its sidebar).
    case share, sharedAccess, sharedAccessHome
    // The home list's live status stream: an events_v2 daemon, and an older one.
    case liveEvents, liveEventsLegacy
    // The same daemon with 105 agents and a status-event burst: the roster's render budget.
    case rosterLive
    // The Agents home on a daemon that advertises `agent_forget`: archived rows offer Close (#380).
    case archivedClose
    // The Agents home on a machine with three running herdr sessions: the session pills (#347).
    case sessions
    // The omp Chat view (#481): the Agents home over `ChatMockTransport`, and a guest's
    // shared omp agent with its Chat tab (#482).
    case chatView, guestChat
    // The Agents home with a long roster and `HERDR_MOCK_WAITING` agents asking (#551).
    case needsYou
    case cachedHome
    // The Agents home with two agent folders and a star, over a daemon that keeps them in
    // memory (#552); `HERDR_MOCK_GROUPS=off` is a server without folders.
    case folders
    // The Agents home on "mac-mini", whose herdr updates itself from the app (#565):
    // `HERDR_MOCK_UPDATE` picks the state (see `ServerUpdateMock`).
    case serverUpdate
    // Herdrup Desktop's pixel-parity references (herdrup-desktop#16): the Agents home over
    // the desktop's fake herdr agent.list, held still (DesktopReferenceMock).
    case desktopReference
    // The HerdrUp account (#698): the first-launch sign-in (1B) in front of the machine list,
    // and Settings › HerdrUp account, over `MockAccountService` (`HERDR_MOCK_ACCOUNT_*`).
    case account
    // Prompt history: the Agents home over a daemon advertising `prompt_log` with canned
    // Needs you / Working / New replies / Earlier entries.
    case promptLog

    static var mode: ScreenshotMock? {
        let env = UITestConfig.environment["HERDR_SCREENSHOT_MOCK"]?.lowercased()
        let arg = UITestConfig.arguments.contains("-herdrScreenshotMock")
        guard env != nil || arg else { return nil }
        switch env {
        case "resize": return .resize
        case "control": return .control
        case "onboarding": return .onboarding
        case "pairing-guidance": return .pairingGuidance
        case "rosterstress": return .rosterStress
        case "liveevents": return .liveEvents
        case "archivedclose": return .archivedClose
        case "sessions": return .sessions
        case "needsyou": return .needsYou
        case "cachedhome": return .cachedHome
        case "folders": return .folders
        case "serverupdate": return .serverUpdate
        case "ordinaryherdr": return .ordinaryHerdr
        case "desktopref": return .desktopReference
        case "liveevents-legacy": return .liveEventsLegacy
        case "rosterlive": return .rosterLive
        case "pane": return .pane
        case "settings": return .settings
        case "share": return .share
        case "sharedaccess": return .sharedAccess
        case "sharedaccesshome": return .sharedAccessHome
        // `htmlpreview` renders the received-document viewer over a file whose script
        // REWRITES the page, so a receipt can read off the rendered text whether the
        // Settings switch let it run. Same view and same @AppStorage key the Gram page
        // uses, so the wiring under test is the shipping one.
        case "htmlpreview": return .htmlPreview
        // `widgets` renders the Live Activity views themselves — the same file the
        // widget extension compiles — over a bright and a dark backdrop, so the layout
        // and its contrast can be LOOKED at. XCUITest cannot see a real Live Activity.
        case "widgets": return .widgets
        case "fileviewers": return .fileViewers
        // `scroll` drives the omp scroll receipt: a real SwiftTerm pane seeded with 200
        // distinct lines of scrollback so a swipe visibly moves the content.
        case "scroll": return .scroll
        // `ccscroll` drives the Claude-Code scroll receipt: a real SwiftTerm pane put
        // into mouse-mode on the normal buffer (like Claude Code) whose stand-in
        // agent redraws shifted content when it RECEIVES an SGR wheel event — so a swipe
        // proves drag → app emits wheel → content moves.
        case "ccscroll": return .ccscroll
        // `busyscroll` drives the BUSY-PANE focus receipt: a real SwiftTerm pane whose stream
        // keeps emitting output, so SwiftTerm's auto-follow writes `contentOffset` continuously.
        // That is the state in which the first two versions of the scroll-tap guard suppressed
        // every tap and left the terminal unfocusable while an agent was working.
        case "busyscroll": return .busyScroll
        // `paging` drives the swipe-between-agents receipt: three distinctively-named agents
        // in the keep-mounted container; a swipe fronts the neighbour and the header changes.
        case "paging": return .paging
        // `backfill` drives the scrollback-backfill receipt: the LIVE stream carries only a
        // short one-screen seed, while agent.read (recent, ansi) returns ~1000 lines of history
        // — so scrollback the swipe reveals can ONLY have come from the connect-time backfill.
        case "backfill": return .backfill
        // `keyframehistory` drives the reconnect-history receipt: agent.read has NO history,
        // the first stream DROPS after its keyframe, and history arrives only inside the
        // keyframes (`history_b64`) — so a swipe can reveal earlier output only if the app
        // seeds scrollback from the keyframe of the in-place reconnect.
        case "keyframehistory": return .keyframeHistory
        // `keyframehistoryread` drives the redundant-history-read receipt: EVERY keyframe
        // carries history, as on a current server, and agent.read (source=recent) is held
        // before it answers, so the `keyframe-history-reads` probe shows whether the app
        // cancelled the mount-time read once the first keyframe made it redundant.
        case "keyframehistoryread": return .keyframeHistoryRead
        // `historypaging` drives the history-paging receipt: see `HistoryPagingDriver`.
        case "historypaging": return .historyPaging
        // `gram` renders the Gram page from a canned owner-view gram.list — the
        // messages, unread badge, claim states, and composer, for a layout FYI.
        case "gram": return .gram
        // Guest access (#312): the invite accept screen, the guest home and the view-only
        // pane in each state, all over GuestMockTransport.
        case "guestaccept": return .guestAccept
        case "guest": return .guest
        case "guestmachine": return .guestMachine
        case "guestpane": return .guestPane
        case "guestpaused": return .guestPaused
        case "guestblocked": return .guestBlocked
        // A host older than guest resizing: it refuses the guest's `pane.set_pty_size`.
        case "guestoldhost": return .guestOldHost
        // `chatview`: the owner's Agents home whose omp agent opens in Chat, over a synthetic
        // paged transcript (`ChatMockTransport`). `guestchat`: the guest's view-only pane of a
        // shared omp agent on a host that serves guests its transcript.
        case "chatview": return .chatView
        case "account": return .account
        case "guestchat": return .guestChat
        case "promptlog": return .promptLog
        default: return .list
        }
    }
}

/// `MockTransport` behind a daemon whose `ping` advertises `agent_forget` (#380), so the
/// archived rows offer Close. The plain mock's ping does not decode, which is the
/// older-daemon path where Close stays hidden.
struct ForgetCapableMockTransport: HerdrTransport {
    private let base = MockTransport()
    func roundTrip(_ requestLine: String) async throws -> String {
        if requestLine.contains(#""method":"ping""#) {
            return #"{"id":"mock","result":{"type":"pong","version":"0.9.4","protocol":16,"capabilities":{"agent_forget":true}}}"#
        }
        return try await base.roundTrip(requestLine)
    }
    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> { base.stream(requestLine) }
}

/// `MockTransport` behind a daemon advertising `prompt_log`, with stateful read tracking for
/// `prompt_log.list` and `prompt_log.mark_read` so UI tests can exercise the D3 sheet.
final class PromptLogMockTransport: HerdrTransport, @unchecked Sendable {
    private let base = MockTransport()
    private let lock = NSLock()
    private var readIDs: Set<String> = []
    private var revision: UInt64 = 1

    func roundTrip(_ requestLine: String) async throws -> String {
        if requestLine.contains(#""method":"ping""#) {
            return #"{"id":"mock","result":{"type":"pong","version":"0.9.9","protocol":22,"capabilities":{"prompt_log":true}}}"#
        }
        if requestLine.contains(#""method":"prompt_log.list""#) {
            if UITestConfig.environment["HERDR_MOCK_PROMPT_LOG_FAIL"] == "1" {
                return #"{"id":"mock","error":{"code":"internal","message":"mock prompt log read failed"}}"#
            }
            let (marked, rev) = lock.withLock { (readIDs, revision) }
            if let machine = Self.stringParam("machine", in: requestLine), !machine.isEmpty {
                return #"{"id":"mock","result":{"entries":[],"open":0,"unread":0,"revision":\#(rev)}}"#
            }
            let includeGuests = Self.boolParam("include_guests", in: requestLine)
            var entries = MockWireFixtures.promptLogOwnerEntries()
            if includeGuests {
                entries.insert(MockWireFixtures.promptLogGuestEntry(), at: 0)
            }
            var open = 0
            var unread = 0
            entries = entries.map { raw in
                var entry = raw
                let id = entry["id"] as? String ?? ""
                let state = entry["state"] as? String ?? "gone"
                if marked.contains(id) {
                    entry["read"] = true
                }
                if state == "working" || state == "queued" {
                    open += 1
                } else if (entry["read"] as? Bool ?? false) == false {
                    unread += 1
                }
                return entry
            }
            let payload: [String: Any] = [
                "id": "mock",
                "result": [
                    "entries": entries,
                    "open": open,
                    "unread": unread,
                    "revision": rev,
                ],
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return String(decoding: data, as: UTF8.self)
        }
        if requestLine.contains(#""method":"prompt_log.mark_read""#) {
            if let machine = Self.stringParam("machine", in: requestLine), !machine.isEmpty {
                let rev = lock.withLock { revision }
                return #"{"id":"mock","result":{"marked":0,"revision":\#(rev)}}"#
            }
            let markAll = Self.boolParam("all", in: requestLine)
            let ids = Self.stringArrayParam("ids", in: requestLine)
            let (markedCount, rev) = lock.withLock { () -> (Int, UInt64) in
                var count = 0
                if markAll {
                    for entry in MockWireFixtures.promptLogOwnerEntries() + [MockWireFixtures.promptLogGuestEntry()] {
                        let state = entry["state"] as? String ?? ""
                        let alreadyRead = entry["read"] as? Bool ?? false
                        if state != "working" && state != "queued", !alreadyRead,
                           let id = entry["id"] as? String, readIDs.insert(id).inserted {
                            count += 1
                        }
                    }
                } else {
                    for id in ids where readIDs.insert(id).inserted {
                        count += 1
                    }
                }
                revision += 1
                return (count, revision)
            }
            return #"{"id":"mock","result":{"marked":\#(markedCount),"revision":\#(rev)}}"#
        }
        return try await base.roundTrip(requestLine)
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        if requestLine.contains("prompt_log.changed") {
            return AsyncThrowingStream { continuation in
                continuation.yield(#"{"id":"mock","result":{"type":"subscription_started"}}"#)
                // Keep open until cancelled.
                continuation.onTermination = { _ in }
            }
        }
        return base.stream(requestLine)
    }

    private static func boolParam(_ key: String, in requestLine: String) -> Bool {
        guard let data = requestLine.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let params = json["params"] as? [String: Any]
        else { return false }
        return params[key] as? Bool ?? false
    }

    private static func stringParam(_ key: String, in requestLine: String) -> String? {
        guard let data = requestLine.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let params = json["params"] as? [String: Any]
        else { return nil }
        return params[key] as? String
    }

    private static func stringArrayParam(_ key: String, in requestLine: String) -> [String] {
        guard let data = requestLine.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let params = json["params"] as? [String: Any]
        else { return [] }
        return params[key] as? [String] ?? []
    }
}

/// The `sessions` mock's stand-in for RootView's session switch (#386): a tap on a pill
/// remounts the home on a client for that session, sharing one `SessionSwitchCache`,
/// exactly as RootView does on a real machine.
struct SessionsMockHome: View {
    @State private var session: String? = "work"
    @State private var generation = 0
    @State private var cache = SessionSwitchCache()

    var body: some View {
        TerminalHomeView(
            client: HerdrClient(transport: SessionsMockTransport(session: session, startedOn: generation)),
            onDisconnect: {}, session: session,
            onSwitchSession: { next in
                session = next
                generation += 1
            },
            sessionCache: cache,
            onTrustHostKey: { _ in false },
            livePaneIDs: MockWireFixtures.demoLivePaneIDs)
        .id(generation)
    }
}

/// `MockTransport` on a machine with three running herdr sessions (work, personal and
/// default) for the session pills receipt (#347). Every session answers with the demo list.
struct SessionsMockTransport: SessionListingTransport {
    private let base = MockTransport()
    /// The session this client addresses, and whether it was reached by a switch.
    let session: String?
    let startedOn: Int

    init(session: String? = "work", startedOn: Int = 0) {
        self.session = session
        self.startedOn = startedOn
    }

    /// After a switch, this session's own `agent.list` is slow (4 s), as on a machine far
    /// away, while the pills' peeks at other sessions answer at once. So the agents can
    /// only appear quickly from what the app already knew (#386).
    func roundTrip(_ requestLine: String) async throws -> String {
        if startedOn > 0, requestLine.contains(#""agent.list""#) {
            try await Task.sleep(nanoseconds: 4_000_000_000)
        }
        return try await base.roundTrip(requestLine)
    }
    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> { base.stream(requestLine) }
    func listSessions() async throws -> [HerdrSession] {
        [HerdrSession(name: "personal", running: true, default: false),
         HerdrSession(name: "work", running: true, default: false),
         HerdrSession(name: "scratch", running: false, default: false),
         HerdrSession(name: "default", running: true, default: true)]
    }
    func roundTrip(_ requestLine: String, inSession session: String?) async throws -> String {
        try await base.roundTrip(requestLine)
    }
}

struct MockGramListQuery {
    let beforeID: String?
    let unreadOnly: Bool
    let onlyQueue: Bool
    let digest: String?
    let agentView: Bool
    let limit: Int?
    let isForkProbe: Bool

    init(_ params: [String: Any]) {
        beforeID = params["before_id"] as? String
        unreadOnly = params["unread_only"] as? Bool == true
        onlyQueue = params["only_queue"] as? Bool == true
        digest = params["if_unchanged_digest"] as? String
        agentView = params["caller_pane_id"] is String
        let requestedLimit = params["limit"] as? Int
        limit = requestedLimit.map { min($0, 500) }
        isForkProbe = requestedLimit == 1 && beforeID == nil && !unreadOnly && !onlyQueue
            && digest == nil && !agentView
    }

    var isHeadPoll: Bool { beforeID == nil && !unreadOnly }
    var validLimit: Bool { (limit ?? 1) > 0 }

    static func unread(_ row: [String: Any]) -> Bool {
        row["direction"] as? String == "agent_to_owner" && row["read_by_owner"] as? Bool == false
    }

    static func applyMarks(_ ids: Set<String>, to rows: inout [[String: Any]]) -> Int {
        var newlyRead = 0
        for index in rows.indices {
            guard let id = rows[index]["id"] as? String, ids.contains(id), unread(rows[index]) else { continue }
            rows[index]["read_by_owner"] = true
            newlyRead += 1
        }
        return newlyRead
    }

    func eligible(_ rows: [[String: Any]]) -> [[String: Any]] {
        unreadOnly ? rows.filter(Self.unread) : rows
    }

    func page(_ rows: [[String: Any]]) -> (messages: [[String: Any]], hasMore: Bool) {
        let size = limit ?? rows.count
        return (Array(rows.prefix(size)), rows.count > size)
    }
}

/// Canned-response transport for the screenshot mock. Its wire answers are
/// `MockWireFixtures` (Tests/HerdrKitTests/MockWireFixtures.swift, compiled into this
/// target too), which MockWireFixtureTests decodes through the real HerdrClient path
/// (the app target can't be compiled on Linux).
struct MockTransport: HerdrTransport {
    /// When true, `pane.stream` seeds MANY lines of scrollback (for the omp UI scroll
    /// receipt) instead of the short screenshot seed. Default false keeps the
    /// buildbox screenshot fixtures unchanged.
    var scrollback = false
    /// When set, this pane is a Claude-Code stand-in (mouse-mode on the normal buffer) that
    /// scrolls in RESPONSE to SGR wheel events the app sends — for the ccscroll receipt.
    var ccDriver: CCScrollDriver?
    /// When true, `pane.stream` keeps APPENDING output after the seed, so SwiftTerm's
    /// auto-follow writes `contentOffset` on every frame. The busy-pane state: the scroll-tap
    /// guard must still let a tap take focus here, and two earlier versions of it did not.
    var busyOutput = false
    /// When true, `agent.read` (source=recent, ansi) returns MANY numbered lines of history
    /// while `pane.stream` seeds only the SHORT one-screen reset — so the scrollback a swipe
    /// reveals can ONLY come from the connect-time backfill path. For the backfill receipt.
    var backfill = false
    /// When set, `pane.stream` carries history only inside its keyframes and `agent.read`
    /// returns none; see `KeyframeHistoryDriver`. For the reconnect and redundant-read receipts.
    var keyframeHistory: KeyframeHistoryDriver?
    /// When set, `pane.stream` and `pane.history` page older history; see `HistoryPagingDriver`.
    var historyPaging: HistoryPagingDriver?
    /// Stateful agent-list source for the refresh-during-scroll regression receipt.
    var rosterDriver: RosterStressDriver?
    var interactionDriver: TerminalInteractionDriver?
    /// Stateful daemon for the live status stream receipt (ping, agent.list and
    /// the all-panes events.subscribe); other requests fall through to the canned
    /// answers below.
    var liveEventsDriver: LiveEventsDriver?
    /// Per-instance `HERDR_MOCK_GRAM_POST_FAIL=N` refusal budget so separate transports arm
    /// independently instead of sharing a process-global counter (herdrup#469).
    let gramPostFailures = GramPostFailureCounter()

    func roundTrip(_ requestLine: String) async throws -> String {
        if let interactionDriver {
            return try await interactionDriver.roundTrip(requestLine)
        }
        if let liveEventsDriver, let answer = await liveEventsDriver.answer(requestLine) {
            return answer
        }
        // ccscroll receipt: any request may carry an SGR wheel event the app sent
        // (via sendText); the driver scrolls the stand-in Claude Code if so.
        ccDriver?.received(requestLine)
        if let avatar = AgentAvatarMockServer.answer(requestLine) { return avatar }
        if AgentAvatarMockServer.enabled, requestLine.contains(#""method":"ping""#) {
            return #"{"id":"mock","result":{"type":"pong","version":"0.9.4","protocol":22,"capabilities":{"agent_avatar":true}}}"#
        }
        // `HERDR_MOCK_BACKGROUND_WORK=1`: a herdr advertising `agent_background_work` whose
        // idle agents carry running background work (option D UI test).
        if UITestConfig.environment["HERDR_MOCK_BACKGROUND_WORK"] == "1",
           requestLine.contains(#""method":"ping""#) {
            return #"{"id":"mock","result":{"type":"pong","version":"0.9.9","protocol":22,"capabilities":{"agent_background_work":true}}}"#
        }
        // `HERDR_MOCK_TURN_ORIGIN=1`: a herdr that keeps turn origins, so Settings' "Only my
        // requests" has no fallback note. Unset, the mock's ping predates capabilities.
        if UITestConfig.environment["HERDR_MOCK_TURN_ORIGIN"] == "1",
           requestLine.contains(#""method":"ping""#) {
            return #"{"id":"mock","result":{"type":"pong","version":"0.9.4","protocol":22,"capabilities":{"turn_origin":true}}}"#
        }
        if requestLine.contains("notifications.status") { return Self.notificationsStatus }
        if requestLine.contains("accounts.list") { return MockWireFixtures.accountsList }
        if requestLine.contains("pane.list") {
            return UITestConfig.environment["HERDR_MOCK_TERMINALS"] == "1"
                ? MockWireFixtures.paneList
                : MockWireFixtures.paneListAgentsOnly
        }
        if requestLine.contains("agent.list") {
            if let rosterDriver {
                return try await rosterDriver.nextAgentList()
            }
            let baseList = UITestConfig.environment["HERDR_MOCK_BACKGROUND_WORK"] == "1"
                ? MockWireFixtures.agentListWithBackgroundWork
                : MockWireFixtures.agentList
            return AgentAvatarMockServer.overlay(baseList)
        }
        if requestLine.contains("pane.history"), let historyPaging {
            return try await historyPaging.page(requestLine)
        }
        if requestLine.contains("agent.read") {
            if let keyframeHistory { return try await keyframeHistory.read(requestLine) }
            return backfill ? Self.backfillRead() : MockWireFixtures.agentRead
        }
        if requestLine.contains("gram.mark_read") {
            let id = Self.requestParamID(requestLine)
            if Self.gramMarkReadFailures.shouldRefuse(id) {
                return Self.gramListRefused
            }
            Self.gramOwnerReads.markRead(id)
            return #"{"id":"mock","result":{}}"#
        }
        if requestLine.contains("gram.list") {
            let request = (try? JSONSerialization.jsonObject(with: Data(requestLine.utf8))) as? [String: Any]
            let query = MockGramListQuery(request?["params"] as? [String: Any] ?? [:])
            guard query.validLimit else {
                return #"{"id":"mock","error":{"code":"invalid_params","message":"limit must be positive"}}"#
            }
            if query.isHeadPoll, !query.isForkProbe,
               Self.gramListFailures.shouldRefuse() {
                return Self.gramListRefused
            }
            // Read state as of when the request arrived, as the daemon computes it.
            let reads = Self.gramOwnerReads.ids
            let list: String
            if Self.gramPaged { list = Self.gramPagedList(query) }
            else if Self.gramImageCount > 0 { list = Self.gramListWithImages }
            else if Self.gramExpiresSaved { list = await Self.gramListExpiringSaved() }
            else if Self.gramHtml { list = Self.gramListWithHtml }
            else if Self.gramQuote { list = Self.gramListWithQuote }
            else if Self.gramWarmArrival.isEnabled, query.isHeadPoll, !query.isForkProbe {
                let stage = Self.gramWarmArrival.nextStage()
                if stage == .delayedArrival {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                list = stage == .initialRead
                    ? Self.markingAllRead(MockWireFixtures.gramList)
                    : Self.gramListWithWarmArrivalUnread
            }
            else if Self.gramBottomArrival.isEnabled, query.isHeadPoll, !query.isForkProbe {
                let arrived = Self.gramBottomArrival.nextPollHasArrivals()
                list = arrived
                    ? Self.gramListWithBottomArrivalCaptionFiles
                    : Self.markingAllRead(MockWireFixtures.gramList)
            }
            else { list = Self.gramNewer ? Self.gramListWithNewer : MockWireFixtures.gramList }
            let answer = Self.applyingOwnerReads(reads, to: Self.gramAllRead ? Self.markingAllRead(list) : list,
                                                 query: query)
            if Self.gramHoldsPollAcrossRead, query.isHeadPoll {
                await Self.gramOwnerReads.holdPastNextRead()
            }
            return answer
        }
        if requestLine.contains("gram.post") {
            let file = Self.recordGramPost(requestLine)
            return gramPostFailures.shouldRefuse(file: file) ? Self.gramPostRefused : MockWireFixtures.gramPosted
        }
        if requestLine.contains("gram.get_file_chunk") {
            let id = Self.requestParamID(requestLine)
            let offset = Self.requestParamOffset(requestLine)
            if offset == 0 {
                Self.gramGetFileRecorder.record(id)
                if let delay = Self.gramFileDelay(for: id) {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
            let content = id == "gh1"
                ? MockWireFixtures.gramHtmlContent
                : (id == "g3" || id.hasPrefix("gi") ? Self.gramImageContent : MockWireFixtures.gramFileContent)
            return Self.gramFileChunkReply(from: content, offset: offset)
        }
        if requestLine.contains("gram.get_file") {
            let id = Self.recordGramGetFile(requestLine)
            if let delay = Self.gramFileDelay(for: id) {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            // g3 is the list fixture's image, and `gi<n>` the image mock's: a real PNG, so
            // the card decodes a preview. gh1 is the HTML mock's report.
            if id == "gh1" { return MockWireFixtures.gramHtmlContent }
            return id == "g3" || id.hasPrefix("gi") ? Self.gramImageContent : MockWireFixtures.gramFileContent
        }
        if requestLine.contains("gram.upload.discard") {
            return #"{"id":"mock","result":{"type":"gram_upload_discarded","discarded":true}}"#
        }
        if requestLine.contains("gram.upload_chunk") { return MockWireFixtures.gramOk }
        if requestLine.contains("gram.delete") { return MockWireFixtures.gramOk }
        if requestLine.contains("agent.prompt") { return Self.agentPrompted }
        if requestLine.contains("pane.set_pty_size") { return MockWireFixtures.panePtySize }
        if requestLine.contains(#""method":"machine.status""#) {
            return #"{"id":"mock","result":{"type":"machine_status","machines":{}}}"#
        }
        return #"{"id":"mock","result":{}}"#
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        if let interactionDriver { return interactionDriver.stream(requestLine) }
        if let liveEventsDriver, requestLine.contains("events.subscribe") {
            return liveEventsDriver.stream()
        }
        // `pane.stream` (the live terminal): reply with the stream_started ack, then a reset
        // seed, then STAY OPEN — so the DEBUG pane shows a rendered SwiftTerm terminal, not an
        // empty one. The scrollback seed (UI test) feeds 200 lines so there is real history to
        // scroll; the default seed is the short screenshot one.
        //
        // IT MUST NOT FINISH, and finishing was a real fixture defect with a long tail. A live
        // `pane.stream` never ends, so the app treats an ended stream as a DROP and reconnects
        // with capped backoff — correct product behaviour. Against a mock that finished
        // immediately, every reconnect re-delivered the reset and appended another 200 lines,
        // forever. Measured in CI at head 18e1daca: the probe reported ydisp=3598 in one pass and
        // ydisp=3777 in the next, a buffer of thousands of lines in a fixture that seeds 200, and
        // growing by one seed per reconnect between passes.
        //
        // The consequences all looked like unrelated bugs:
        //   - The scroll view's contentSize tracked roughly 200 lines while `yDisp` ran past 3500,
        //     so a tap resolved to buffer row 186 while the DRAWN window was 3598...3621. The
        //     selection was real and off-screen, which is why the highlight was never painted and
        //     why four rounds of hunting in SwiftTerm's renderer found nothing wrong with it.
        //   - `testBackfillMakesHistoryScrollable`'s "terminal is static when untouched" premise
        //     failed at diff 0.08549 against a 0.02 ceiling, because content genuinely kept
        //     arriving.
        //
        // Not finishing is sufficient: the stream's storage holds the continuation for as long as
        // the consumer iterates, so the pane simply waits for frames that never come — exactly
        // what a quiet live pane looks like. This is what the ccDriver branch below has always
        // done, for the same reason.
        if requestLine.contains("pane.stream") {
            if let historyPaging { return historyPaging.stream() }
            if let keyframeHistory { return keyframeHistory.stream() }
            if let driver = ccDriver {
                // Claude-Code stand-in: keep the stream OPEN so the driver can push
                // redraws in response to wheel events the app sends.
                //
                // IT PINGS TOO, for the same reason the plain branch does. A review flagged this
                // branch as the remaining instance of the defect class the plain branch just fixed:
                // held open but SILENT, so a ccDriver pane left idle past the 50s stall
                // watchdog would be re-seeded mid-test. No current test mounts one that long, so
                // this is latent rather than active — which is exactly when it is cheap to close,
                // and leaving one branch of a two-branch function wrong is how the plain branch's
                // bug survived as long as it did.
                return AsyncThrowingStream { continuation in
                    continuation.yield(MockWireFixtures.paneStreamAck)
                    driver.attach(continuation)
                    let pings = Self.keepAlive(continuation)
                    continuation.onTermination = { _ in pings.cancel() }
                }
            }
            let reset = scrollback ? Self.scrollbackResetFrame() : MockWireFixtures.paneStreamReset
            return AsyncThrowingStream { continuation in
                continuation.yield(MockWireFixtures.paneStreamAck)
                continuation.yield(reset)
                // AND THEN KEEP PINGING, because silence is not the same as being alive.
                //
                // Removing finish() stopped the reconnect-on-stream-end loop, but left this mock
                // MUTE — and the app's stall watchdog treats a mute stream as a stuck one. It
                // polls every 5s and, at 50s without any event (streamStuckTimeout), writes
                // "no response for 50s; reconnecting…" into the terminal and re-runs start(),
                // which delivers another ack and another 200-line reset. So the re-seed returned
                // by a slower route: a review measured testTerminalScrollsWhenSwiped taking 85.5s
                // against this fixture with the pane mounted from launch, which is well past the
                // 50s threshold.
                //
                // A real daemon pings about every 20s, which is what the 50s timeout is sized
                // against (2.5x, so one dropped ping is tolerated). The fixture now does the same
                // thing, and `.ping` is a first-class frame in the wire protocol
                // (HerdrKit/Wire.swift:649, decoded at :705) carrying nothing but seq and epoch —
                // so it refreshes lastStreamActivity without touching the emulator, the buffer, or
                // the rendered frame. That last property matters: several UI tests assert the
                // terminal is byte-identical when untouched, so a keepalive that DREW anything
                // would trade one false failure for another.
                let pings = Self.keepAlive(continuation)
                // BUSY-PANE OUTPUT: emit a line about eight times a second so SwiftTerm's
                // auto-follow writes `contentOffset` on every frame, growing scrollback exactly
                // as a working agent's does.
                //
                // FRAME TYPE IS `data`, and getting that wrong is why the first version of this
                // mock produced NOTHING. StreamFrame accepts only reset/data/resize/ping/exited
                // (Wire.swift:708-729) and decoding is deliberately STRICT — an unknown frame
                // throws, which tears the stream down and reconnects, so my invented "append"
                // yielded a reconnect loop and no output at all. The busy-pane test caught it by
                // measuring its own premise (ydisp must advance) rather than assuming it.
                //
                // EVERY LINE LOOKS DIFFERENT, for the reason `scrollbackResetFrame` records.
                // The lines used to share one sentence, so once the screen was full of them a
                // 2 s window of real streaming (~16 rows of scroll) changed only the digits:
                // CI 37732782216 measured diff=0.002 against the receipt's 0.005 floor while
                // its attached screenshots showed lines 0003-0036 become 0023-0056. A per-line
                // letter and bar length make a scroll change most rows, and the bar stays short
                // enough not to wrap on a portrait iPhone grid.
                let busy = Task { [busyOutput] in
                    guard busyOutput else { return }
                    var n = 1
                    var seq: UInt64 = 10_000
                    let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 120_000_000)
                        guard !Task.isCancelled else { break }
                        let letter = letters[n % letters.count]
                        let bar = String(repeating: letter, count: 4 + (n * 7) % 26)
                        let line = String(format: "BUSY line %04d %@ %@\r\n", n, String(letter), bar)
                        let b64 = Data(line.utf8).base64EncodedString()
                        continuation.yield("{\"stream\":\"pane.bytes\",\"frame\":\"data\",\"seq\":\(seq),\"epoch\":7,\"data_b64\":\"\(b64)\"}")
                        n += 1; seq += 1
                    }
                }
                // Stop pinging when the consumer goes away, so a torn-down pane does not leave a
                // timer running for the life of the process.
                continuation.onTermination = { _ in pings.cancel(); busy.cancel() }
                // DELIBERATELY NO finish(): a finished stream is a dropped stream. See above.
            }
        }
        return AsyncThrowingStream { $0.finish() }
    }

    /// A reset frame carrying 200 DISTINCT numbered lines so the terminal has real
    /// scrollback and a swipe visibly changes the rendered content. Hides the cursor
    /// (ESC[?25l) so an un-swiped terminal renders byte-identically frame to frame —
    /// which makes the UI test's "did the content move?" an exact before/after image
    /// compare with no blinking-cursor false positive. Same reset shape as
    /// `paneStreamReset`; base64 built at runtime (DEBUG/UI-test-only, not a fixture).
    ///
    /// EVERY ROW LOOKS DIFFERENT, not just its three-digit number. The rows used to
    /// share one sentence, so a real scroll of a whole screen changed only the digits:
    /// measured at head 45ba03b the pixel difference after three firm drags was 0.0289
    /// against ScrollTests' 0.10 floor, and the receipt failed while the screenshots it
    /// attached showed the top line moving from 170 to 085 — a working scroll reported
    /// as the dead-scroll symptom. A per-row letter and a per-row bar length make a
    /// one-screen shift change most of the pixels, so the floor now separates a real
    /// scroll from a dead one instead of separating nothing.
    static func scrollbackResetFrame() -> String {
        var body = "\u{1b}[?25l"   // hide cursor: static frames stay byte-identical
        for i in 1...200 { body += Self.variedLine("SCROLLTEST", i, digits: 3) }
        body += "SCROLLTEST end, swipe down to reveal earlier lines"
        let b64 = Data(body.utf8).base64EncodedString()
        return "{\"stream\":\"pane.bytes\",\"frame\":\"reset\",\"seq\":0,\"epoch\":7,\"cols\":80,\"rows\":24,\"data_b64\":\"\(b64)\"}"
    }

    /// An `agent.read` response (source=recent, format=ansi) carrying ~1000 DISTINCT numbered
    /// lines as ANSI — the history the app's connect-time backfill prepends into SwiftTerm's
    /// scrollback. `\r\n` endings (no staircase), cursor hidden (ESC[?25l) so static frames stay
    /// byte-identical for the before/after image compare. Built at runtime (DEBUG/UI-test only);
    /// JSONSerialization escapes the ESC + control bytes in the `text` field.
    ///
    /// Rows differ by more than their number, for the reason `scrollbackResetFrame`
    /// records: one shared sentence made a real one-screen scroll a ~3% pixel change,
    /// which is not a signal the receipt's 10% floor can read.
    static func backfillRead() -> String {
        var body = "\u{1b}[?25l"   // hide cursor: static frames stay byte-identical
        for i in 1...1000 { body += Self.variedLine("BACKFILL", i, digits: 4) }
        body += "BACKFILL end, swipe down to reveal earlier lines"
        let payload: [String: Any] = ["id": "mock", "result": ["read": [
            "pane_id": "w1:p1", "text": body, "truncated": false,
            "source": "recent", "format": "ansi"]]]
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        return String(data: data, encoding: .utf8) ?? MockWireFixtures.agentRead
    }

    /// Row `n` of the scroll and backfill fixtures: "<prefix> line <n> <letter> <bar>", the
    /// letter and the bar length (8 + (n*7) % 44) varying with `n` so a one-screen scroll
    /// changes most of the pixels (see `scrollbackResetFrame`). `digits` zero-pads `n`.
    /// The busy-output lines use a different bar on purpose and do not come from here.
    static func variedLine(_ prefix: String, _ n: Int, digits: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        let letter = letters[n % letters.count]
        let bar = String(repeating: letter, count: 8 + (n * 7) % 44)
        return String(format: "\(prefix) line %0\(digits)d %@ %@\r\n", n, String(letter), bar)
    }

    /// `notifications.status` for the Settings mock. `HERDR_MOCK_PUSH_STATE` picks the daemon's
    /// answer: a status `state` (default `relay_ready`), or `legacy` for a daemon that predates
    /// the method and rejects the request line. Both shapes are decoded in PushRelayTests.
    static var notificationsStatus: String {
        let state = UITestConfig.environment["HERDR_MOCK_PUSH_STATE"] ?? "relay_ready"
        if state == "legacy" {
            return #"{"id":"","error":{"code":"invalid_request","message":"invalid request: unknown variant `notifications.status`"}}"#
        }
        return #"{"id":"mock","result":{"type":"notifications_status","state":"\#(state)","mode":"auto","relay_url":"https://push.herdrup.app","devices":1,"relay_devices":1}}"#
    }

    /// `MockWireFixtures.agentRead` under its old name, for the agent.read callers not yet
    /// moved (their lines are being edited on another branch).

    /// `HERDR_MOCK_GRAM_PAGED=1`: `gram.list` answers as a store two pages deeper than
    /// `gramList`, so the Gram paging UI test can scroll to the top. The first page is
    /// `gramList`'s rows with `has_more`, so its oldest row (g9) is the cursor; `before_id`
    /// g9 answers `gramOlderRows` (24 rows, more than a screen, `has_more`), and `before_id` go24 answers
    /// `gramOldestRows` (one row, the end). Mirrored in MockWireFixtureTests, where every
    /// answer is machine-checked to decode and page contiguously.
    static var gramPaged: Bool {
        UITestConfig.environment["HERDR_MOCK_GRAM_PAGED"] == "1"
    }

    static func gramPagedList(_ query: MockGramListQuery) -> String {
        if query.beforeID == "g9" {
            GramPagingMock.shared.served(1)
            return MockWireFixtures.gramListAnswer(rows: [MockWireFixtures.gramOlderRows], hasMore: true)
        }
        if query.beforeID == "go24" {
            GramPagingMock.shared.served(2)
            return MockWireFixtures.gramListAnswer(rows: [MockWireFixtures.gramOldestRows], hasMore: false)
        }
        // A head poll asks for max(page, loaded) rows, so a daemon's answer covers every page
        // the client already holds. Answering with the first page alone would cut the older
        // rows off the list on the next poll.
        let pages = [MockWireFixtures.gramListRows, MockWireFixtures.gramOlderRows, MockWireFixtures.gramOldestRows].prefix(GramPagingMock.shared.depth + 1)
        return MockWireFixtures.gramListAnswer(rows: Array(pages), hasMore: pages.count < 3)
    }

    /// `MockWireFixtures.gramPosted` under its old name, for the gram.post caller not yet
    /// moved (its line is being edited on another branch).

    /// Every `gram.post` the app sent, in order: its `to` (nil for the shared queue), its
    /// `text`, and its attachment as `name@upload_id`. Read by the Gram UI tests via
    /// GramView's DEBUG `gram-post-calls` probe.
    static var gramPostLog: [(to: String?, text: String, file: String?)] { gramPostRecorder.posts }

    /// `gramPostLog` as the probe's accessibility value: one `to=<name|queue> text=<text>`
    /// per post, plus ` file=<name>@<upload_id>` for an attachment, separated by newlines.
    static var gramPostLogSummary: String {
        gramPostLog.map { post in
            "to=\(post.to ?? "queue") text=\(post.text)" + (post.file.map { " file=\($0)" } ?? "")
        }.joined(separator: "\n")
    }

    /// The refusal `HERDR_MOCK_GRAM_POST_FAIL` answers an attachment post with.
    static let gramPostRefused =
        #"{"id":"mock","error":{"code":"internal","message":"The gram store is busy."}}"#

    private static let gramPostRecorder = GramPostRecorder()

    /// `gram.get_file` calls answered per message id, for GramView's DEBUG
    /// `gram-get-file-calls` probe: "g2=0 g3=1 g11=0 g12=0", the list fixture's two files
    /// and two expired files always listed, then any other id asked for.
    static var gramGetFileSummary: String {
        let counts = gramGetFileRecorder.counts
        let listed = ["g2", "g3", "g11", "g12"]
        let ids = listed + counts.keys.filter { !listed.contains($0) }.sorted()
        return ids.map { "\($0)=\(counts[$0] ?? 0)" }.joined(separator: " ")
    }

    /// `HERDR_MOCK_GRAM_EXPIRE_SAVED=1`: the store expires the list fixture's files (g2's zip,
    /// g3's image) once the owner has saved their message, so the next `gram.list` answers a
    /// saved one with its file as `expired_file` (herdr#298). A copy saved while its file was
    /// live must then stop offering it in Saved.
    static var gramExpiresSaved: Bool {
        UITestConfig.environment["HERDR_MOCK_GRAM_EXPIRE_SAVED"] == "1"
    }

    @MainActor
    static func gramListExpiringSaved() -> String {
        var list = MockWireFixtures.gramList
        for (id, name) in [("g2", "amigo-poc-scaffold.zip"), ("g3", "vetrina-live.png")]
        where SavedGramStore.shared.isSaved(id) {
            list = list.replacingOccurrences(of: #""file":{"name":"\#(name)""#,
                                             with: #""expired_file":{"name":"\#(name)""#)
        }
        return list
    }

    private static let gramGetFileRecorder = GramGetFileRecorder()

    private static func recordGramGetFile(_ requestLine: String) -> String {
        let id = requestParamID(requestLine)
        gramGetFileRecorder.record(id)
        return id
    }

    /// The request's `params.id` ("" when absent).
    private static func requestParamID(_ requestLine: String) -> String {
        let object = (try? JSONSerialization.jsonObject(with: Data(requestLine.utf8))) as? [String: Any]
        return (object?["params"] as? [String: Any])?["id"] as? String ?? ""
    }

    /// The request's `params.offset` (0 when absent).
    private static func requestParamOffset(_ requestLine: String) -> Int {
        let object = (try? JSONSerialization.jsonObject(with: Data(requestLine.utf8))) as? [String: Any]
        let params = object?["params"] as? [String: Any]
        return (params?["offset"] as? Int) ?? (params?["offset"] as? NSNumber)?.intValue ?? 0
    }

    /// Converts a canned `gram_file_content` reply JSON into a bounded `gram_file_chunk`
    /// reply at `offset`.
    private static func gramFileChunkReply(from contentJSON: String, offset: Int) -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(contentJSON.utf8))) as? [String: Any],
              let result = object["result"] as? [String: Any],
              let name = result["name"] as? String,
              let mime = result["mime"] as? String,
              let encoded = result["data_base64"] as? String,
              let bytes = Data(base64Encoded: encoded) else {
            return #"{"id":"mock","error":{"code":"internal","message":"bad mock fixture"}}"#
        }
        let clampedOffset = min(max(offset, 0), bytes.count)
        let chunkEnd = min(clampedOffset + HerdrClient.gramMaxChunkBytes, bytes.count)
        let slice = bytes.subdata(in: clampedOffset..<chunkEnd)
        let reply: [String: Any] = [
            "id": "mock",
            "result": [
                "type": "gram_file_chunk",
                "name": name,
                "mime": mime,
                "size": bytes.count,
                "offset": clampedOffset,
                "data_base64": slice.base64EncodedString(),
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: reply) else {
            return #"{"id":"mock","error":{"code":"internal","message":"bad mock fixture"}}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The ids `gram.mark_read` has marked: like the daemon, later `gram.list` answers report
    /// them read. Without this every poll after a Read all put the count straight back.
    private static let gramOwnerReads = GramOwnerReads()

    /// `HERDR_MOCK_GRAM_LIST_FAIL=1`: refuses every page head `gram.list` after the process's
    /// first. The home's fork probe is not counted (`isForkProbe`).
    /// Process-wide, like `gramOwnerReads`, so a transport made later cannot let one more list
    /// through.
    private static let gramListFailures = GramListFailureGate()

    /// `HERDR_MOCK_GRAM_MARK_READ_FAIL=1`: refuses the first `gram.mark_read` attempt per
    /// message ID (simulating a transient wake/reconnect error), then succeeds on retry.
    private static let gramMarkReadFailures = GramMarkReadFailureGate()

    /// `HERDR_MOCK_GRAM_WARM_ARRIVAL=1`: first head `gram.list` answers all-read (0 unread) so
    /// `GramInboxStore` warms up, then the second head `gram.list` (returning from another tab)
    /// pauses 400 ms (simulating SSH latency while the feed lands on stale 0-unread data) and
    /// delivers 7 new unread messages spanning more than one screen.
    private static let gramWarmArrival = GramWarmArrivalGate()

    /// `HERDR_MOCK_GRAM_BOTTOM_ARRIVAL=1`: first head `gram.list` answers all-read (0 unread)
    /// so the feed opens pinned at the bottom (`g1`), then the next poll delivers 4 consecutive
    /// unread caption+MP3 messages from `explainer` (~440 pt total, well past `slack: 24` yet
    /// fitting on screen on both iPhone and iPad) without any user scroll.
    private static let gramBottomArrival = GramBottomArrivalGate()

    /// `HERDR_MOCK_GRAM_BOTTOM_ARRIVAL_MANUAL=1`: hold `gramBottomArrival` until a UI test
    /// taps its fixture control and calls `releaseGramBottomArrival()`.
    static var gramBottomArrivalManual: Bool {
        UITestConfig.environment["HERDR_MOCK_GRAM_BOTTOM_ARRIVAL_MANUAL"] == "1"
    }

    static func releaseGramBottomArrival() {
        gramBottomArrival.release()
    }

    /// The refusal `HERDR_MOCK_GRAM_LIST_FAIL` answers a head list with.
    static let gramListRefused =
        #"{"id":"mock","error":{"code":"internal","message":"The gram store is unreachable."}}"#

    /// Count unread rows after applying marks but before limiting the sidebar's one-row probe.
    static func applyingOwnerReads(_ reads: Set<String>, to list: String, query: MockGramListQuery) -> String {
        guard query.unreadOnly || !reads.isEmpty,
              var object = (try? JSONSerialization.jsonObject(with: Data(list.utf8))) as? [String: Any],
              var result = object["result"] as? [String: Any],
              var messages = result["messages"] as? [[String: Any]]
        else { return list }
        let newlyRead = MockGramListQuery.applyMarks(reads, to: &messages)
        if query.unreadOnly {
            let unread = query.eligible(messages)
            let page = query.page(unread)
            result["unread_count"] = unread.count
            result["has_more"] = page.hasMore
            result["messages"] = page.messages
        } else {
            result["messages"] = messages
            if let count = result["unread_count"] as? Int { result["unread_count"] = max(0, count - newlyRead) }
        }
        object["result"] = result
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return list }
        return String(decoding: data, as: UTF8.self)
    }

    /// `HERDR_MOCK_GRAM_HOLD_POLL=1`: every head `gram.list` after the page's first (its
    /// polls, a Refresh) is answered with the read state of when it ARRIVED, held until a
    /// second after the next `gram.mark_read` (or 4 s without one). A Refresh tapped just
    /// before Read all is then in flight across the pass and lands after it, as a slow
    /// round trip can.
    static var gramHoldsPollAcrossRead: Bool {
        UITestConfig.environment["HERDR_MOCK_GRAM_HOLD_POLL"] == "1"
    }

    /// `HERDR_MOCK_GRAM_FILE_DELAY=g3=10`: seconds `gram.get_file` waits before answering
    /// for that id (comma-separated pairs), so a UI test can hold a download in flight.
    private static func gramFileDelay(for id: String) -> Double? {
        guard let spec = UITestConfig.environment["HERDR_MOCK_GRAM_FILE_DELAY"] else { return nil }
        for pair in spec.split(separator: ",") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2, parts[0] == id, let seconds = Double(parts[1]) { return seconds }
        }
        return nil
    }

    /// `HERDR_MOCK_GRAM_NEWER=1`: `gram.list` answers `gramList` with `gramNewerRows` above
    /// its newest message, so the image (g3) sits above the fold on every device when the
    /// feed opens at the newest. `=unread`: the newer agent messages are unread too, so more
    /// unread messages lie below the fold than one screen from the first unread shows.
    static var gramNewer: Bool { gramNewerSetting == "1" || gramNewerSetting == "unread" }

    private static var gramNewerSetting: String? {
        UITestConfig.environment["HERDR_MOCK_GRAM_NEWER"]
    }

    static var gramListWithNewer: String {
        MockWireFixtures.gramList.replacingOccurrences(
            of: #""messages":["#,
            with: #""messages":["# + gramNewerRows(unread: gramNewerSetting == "unread") + ",")
    }

    static var gramListWithWarmArrivalUnread: String {
        markingAllRead(MockWireFixtures.gramList).replacingOccurrences(
            of: #""messages":["#,
            with: #""messages":["# + gramNewerRows(unread: true) + ",")
    }

    static var gramListWithBottomArrivalCaptionFiles: String {
        markingAllRead(MockWireFixtures.gramList).replacingOccurrences(
            of: #""messages":["#,
            with: #""messages":["# + gramBottomArrivalRows + ",")
    }

    /// Four consecutive caption+MP3 unread messages from `explainer` (`gb1`–`gb4`, newest first),
    /// matching the multi-file burst reported on iPad while fitting on one screen on both iPhone
    /// and iPad once settled at the bottom.
    private static var gramBottomArrivalRows: String {
        let specs: [(id: String, caption: String, file: String, size: Int, offsetMs: UInt64)] = [
            ("gb4", "EXPLAINER: speed test D-brisk-direction-speed-1.15", "D-brisk-direction-speed-1.15.mp3", 488_448, 240_000),
            ("gb3", "EXPLAINER: speed test C-brisk-direction-speed-1.05", "C-brisk-direction-speed-1.05.mp3", 532_480, 180_000),
            ("gb2", "EXPLAINER: speed test B-speed-1.25", "B-speed-1.25.mp3", 454_656, 120_000),
            ("gb1", "EXPLAINER: speed test A-speed-1.15", "A-speed-1.15.mp3", 482_304, 60_000),
        ]
        return specs.map { spec in
            let at = 1723041360000 + spec.offsetMs
            return #"{"id":"\#(spec.id)","direction":"agent_to_owner","from":"explainer","text":"\#(spec.caption)","created_unix_ms":\#(at),"read_by_owner":false,"file":{"name":"\#(spec.file)","size":\#(spec.size),"mime":"audio/mpeg","sha256":"9f2c0a1b7d3e4f5061728394a5b6c7d8e9f0a1b2c3d4e5f60718293a4b5c6d7e"}}"#
        }.joined(separator: ",")
    }

    /// `HERDR_MOCK_GRAM_READ=1`: every message in `gram.list` answers read, so the feed has
    /// nothing unread and opens at the newest message.
    static var gramAllRead: Bool {
        UITestConfig.environment["HERDR_MOCK_GRAM_READ"] == "1"
    }

    private static func markingAllRead(_ list: String) -> String {
        list.replacingOccurrences(of: #""read_by_owner":false"#, with: #""read_by_owner":true"#)
    }

    /// `HERDR_MOCK_GRAM_HTML=1`: `gram.list` answers `gramList` with `gramHtmlRow` above its
    /// newest message: an HTML file, which opens in the web viewer rather than QuickLook.
    static var gramHtml: Bool {
        UITestConfig.environment["HERDR_MOCK_GRAM_HTML"] == "1"
    }

    static var gramListWithHtml: String {
        MockWireFixtures.gramList.replacingOccurrences(of: #""messages":["#, with: #""messages":["# + MockWireFixtures.gramHtmlRow + ",")
    }

    /// `HERDR_MOCK_GRAM_QUOTE=1`: `gram.list` answers `gramList` with `gramQuoteRow` above its
    /// newest message: a reply whose quoted original was deleted.
    static var gramQuote: Bool {
        UITestConfig.environment["HERDR_MOCK_GRAM_QUOTE"] == "1"
    }

    static var gramListWithQuote: String {
        MockWireFixtures.gramList.replacingOccurrences(of: #""messages":["#, with: #""messages":["# + MockWireFixtures.gramQuoteRow + ",")
    }

    /// `HERDR_MOCK_GRAM_IMAGES=N`: `gram.list` answers `gramList` with N image messages (each
    /// `gram.get_file` answers the g3 PNG) above its newest message, each followed by a
    /// three-line text, so a scroll through the feed keeps carrying pictures on and off screen.
    static var gramImageCount: Int {
        Int(UITestConfig.environment["HERDR_MOCK_GRAM_IMAGES"] ?? "") ?? 0
    }

    static var gramListWithImages: String {
        let rows = (1...gramImageCount).reversed().map { n in
            let at = 1723041360000 + UInt64(n) * 120_000
            let text = #"{"id":"gt\#(n)","direction":"agent_to_owner","from":"vetrina","text":"Frame \#(n) notes.\nLine two.\nLine three.","created_unix_ms":\#(at + 60_000),"read_by_owner":true}"#
            let image = #"{"id":"gi\#(n)","direction":"agent_to_owner","from":"vetrina","text":"","created_unix_ms":\#(at),"read_by_owner":true,"file":{"name":"frame-\#(n).png","size":413,"mime":"image/png","sha256":"9f2c0a1b7d3e4f5061728394a5b6c7d8e9f0a1b2c3d4e5f60718293a4b5c6d7e"}}"#
            return text + "," + image
        }.joined(separator: ",")
        return MockWireFixtures.gramList.replacingOccurrences(of: #""messages":["#, with: #""messages":["# + rows + ",")
    }

    /// Fourteen five-line messages, newer than g1 and newest first: taller together than any
    /// screen the tests run on. Read, or with the agents' seven unread.
    static func gramNewerRows(unread: Bool) -> String {
        (1...14).reversed().map { n in
            let fromAgent = !n.isMultiple(of: 2)
            let from = fromAgent
                ? #""direction":"agent_to_owner","from":"vetrina""#
                : #""direction":"owner_to_agent","from":"owner","to":"vetrina""#
            let read = !(unread && fromAgent)
            return #"{"id":"gn\#(n)",\#(from),"text":"Status \#(n).\nLine two.\nLine three.\nLine four.\nLine five.","created_unix_ms":\#(1723041360000 + n * 60000),"read_by_owner":\#(read)}"#
        }.joined(separator: ",")
    }

    /// Records a `gram.post`; returns its attachment as `name@upload_id`, or nil without one.
    private static func recordGramPost(_ requestLine: String) -> String? {
        let object = (try? JSONSerialization.jsonObject(with: Data(requestLine.utf8))) as? [String: Any]
        let params = object?["params"] as? [String: Any] ?? [:]
        let file = (params["file"] as? [String: Any]).map {
            "\($0["name"] as? String ?? "")@\($0["upload_id"] as? String ?? "")"
        }
        gramPostRecorder.append(
            to: params["to"] as? String, text: params["text"] as? String ?? "", file: file)
        return file
    }

    /// The `gram.get_file` reply for the list fixture's image (g3): a 32 x 18 gradient PNG,
    /// small enough to inline, real enough for the card's ImageIO decode.
    static let gramImageContent =
        #"{"id":"mock","result":{"type":"gram_file_content","name":"vetrina-live.png","mime":"image/png","size":413,"data_base64":"iVBORw0KGgoAAAANSUhEUgAAACAAAAASCAIAAAC1qksFAAABZElEQVR42o2SPUsDQRCGZ+b+lkUKkQgKKQIKYhpLO4lIAgqmsrK0UBC0sLVXRMTCwsLCwsb/st5tbvfma3NCCHOz7zvPzOzixtovYaiaH1RkAgxEbVDlgAmIKSurJMDNwU+ytU7Kn8TyyeZ0I5UkWgm4vf5N6BQSBlWuhBTsBBgNv7QNA2m1h0QP2axUZHC89akrGltPRc/SAXZGH05FsIZegUFCBOyN38UEYGxghgCNjDxJShmc7L7abOwR3HyM2cWKIzZBBhzsP7dZtyLwHjuADUgtIE2J08On9kOe6YoKCektmbxoFwLeXLwlABttBVIIugx5lgZwd/li1U0G4sXqIzZBgdS1u3xF57PHfExKLQNibDFlCbkETI8e/IqQ3pKty5GOl01Qr+jk+J6LiPMNkjhAKXM30oLz2a1sTU1Qrgh5LUwgATUSz06vxcWqir1IGaSVsgkWiysqqP+DXO2t//8AaXuKJu4OmmAAAAAASUVORK5CYII="}}"#

    static let agentPrompted =
        #"{"id":"mock","result":{"type":"agent_prompted","delivery":"submitted"}}"#


    /// `MockWireFixtures.paneStreamAck` under its old name, for the stream caller not yet
    /// moved (its neighbours are being edited on another branch).
    /// A keepalive `pane.stream` ping, the frame a real daemon sends about every 20s and the one
    /// the 50s stall watchdog is sized against. Carries only `seq` and `epoch`
    /// (HerdrKit/Wire.swift:705 decodes exactly those), so it proves the stream is alive without
    /// touching the emulator or changing a single rendered pixel — which several UI tests depend
    /// on, since they assert the terminal is byte-identical while untouched.
    static func paneStreamPing(seq: UInt64, epoch: UInt64) -> String {
        #"{"stream":"pane.bytes","frame":"ping","seq":\#(seq),"epoch":\#(epoch)}"#
    }

    /// Sends `paneStreamPing` on `continuation` every 20 s, as the server does, until the
    /// returned task is cancelled; every open mock stream needs it, because the app's stall
    /// watchdog treats a silent stream as a stuck one (see `stream(_:)`). The caller cancels
    /// the task in `onTermination`.
    static func keepAlive(_ continuation: AsyncThrowingStream<String, Error>.Continuation) -> Task<Void, Never> {
        Task {
            var seq: UInt64 = 1
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)   // 20s, like the server
                guard !Task.isCancelled else { break }
                continuation.yield(paneStreamPing(seq: seq, epoch: 7))
                seq += 1
            }
        }
    }

    /// A decoded blocked agent for the pane screenshot: status "blocked" groups
    /// as NEEDS YOU, so the pane renders its status badge. No composer field, so
    /// input falls to rawKeys — fine for a static shot.
    static let demoPaneAgent: AgentInfo? = try? JSONDecoder().decode(
        AgentInfo.self,
        from: Data(#"{"pane_id":"w1:p1","name":"jarvis","agent":"claude","agent_status":"blocked","cwd":"/root/herdr-ios","terminal_title_stripped":"asking to run tests"}"#.utf8))

    /// A distinctively-named agent for the `paging` receipt. Name == kind == cwd folder (all the same
    /// distinctive word), so the deduped header heading collapses to just that word (e.g. "ALFA") —
    /// which an XCUITest asserts CHANGES after a swipe fronts the neighbour. The `frontIs` CONTAINS
    /// match still keys off that word. Force-decoded: the literal is fixed + valid.
    static func pagingAgent(kind: String, pane: String) -> AgentInfo {
        try! JSONDecoder().decode(AgentInfo.self, from: Data(
            #"{"pane_id":"\#(pane)","name":"\#(kind)","agent":"\#(kind)","agent_status":"idle","cwd":"/root/\#(kind)"}"#.utf8))
    }
}

/// The `gram.post` calls MockTransport answered (`to`, `text`, and `name@upload_id` for an
/// attachment), in order, shared across the transport values the app builds. Read through
/// `MockTransport.gramPostLog`.
final class GramPostRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(to: String?, text: String, file: String?)] = []

    var posts: [(to: String?, text: String, file: String?)] { lock.withLock { stored } }

    func append(to: String?, text: String, file: String?) {
        lock.withLock {
            stored.append((to: to, text: text, file: file))
        }
    }

    func reset() { lock.withLock { stored = [] } }
}

/// Per-`MockTransport` `HERDR_MOCK_GRAM_POST_FAIL=N` refusal counter: the first N attachment
/// posts of new uploads on this transport are refused, without leaking across transport
/// instances (herdrup#469). An upload refused once is accepted when posted again, on any
/// transport: the composer's retry can arrive on a newer transport, whose own budget would
/// otherwise refuse the retry too (herdrup#987).
final class GramPostFailureCounter: @unchecked Sendable {
    /// Uploads refused on any transport in this process.
    private static let refused = RefusedUploads()

    /// A UI test reusing the app (UITestReset): no upload refused yet.
    static func resetForUITest() { refused.removeAll() }

    private let lock = NSLock()
    private var remaining: Int

    init(remaining: Int = Int(UITestConfig.environment["HERDR_MOCK_GRAM_POST_FAIL"] ?? "") ?? 0) {
        self.remaining = remaining
    }

    /// True when this post should be refused (only attachment posts of uploads not refused
    /// before decrement the counter).
    func shouldRefuse(file: String?) -> Bool {
        guard let file else { return false }
        if Self.refused.contains(file) { return false }
        let refuse = lock.withLock {
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
        if refuse { Self.refused.insert(file) }
        return refuse
    }
}

/// Process-wide set of upload keys `GramPostFailureCounter` refused once.
private final class RefusedUploads: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: Set<String> = []

    func contains(_ key: String) -> Bool { lock.withLock { keys.contains(key) } }
    func insert(_ key: String) { lock.withLock { _ = keys.insert(key) } }
    func removeAll() { lock.withLock { keys = [] } }
}

/// `HERDR_MOCK_GRAM_LIST_FAIL=1` gate: the first page head `gram.list` (the page's first load;
/// the home's fork probe opens first and is not counted)
/// answers, so messages are on screen, and every later one is refused, so a manual Refresh
/// fails while they are. The 6 s poll asks the same request as a Refresh, so it fails too; it
/// writes only the banner's `refreshNote`, never the manual outcome. Read all's `unread_only`
/// fetch and older pages are not head lists and still answer.
final class GramListFailureGate: @unchecked Sendable {
    private let lock = NSLock()
    private let enabled: Bool
    private var headLists = 0

    init(enabled: Bool = UITestConfig.environment["HERDR_MOCK_GRAM_LIST_FAIL"] == "1") {
        self.enabled = enabled
    }

    /// True when this head list should be refused: every one after the first.
    func shouldRefuse() -> Bool {
        guard enabled else { return false }
        return lock.withLock { () -> Bool in
            headLists += 1
            return headLists > 1
        }
    }

    func reset() { lock.withLock { headLists = 0 } }
}

/// `HERDR_MOCK_GRAM_MARK_READ_FAIL=1` gate: refuses the first `gram.mark_read` attempt for
/// each message ID, then lets retries succeed, modeling a transient wake/reconnect failure.
final class GramMarkReadFailureGate: @unchecked Sendable {
    private let lock = NSLock()
    private let enabled: Bool
    private var failedOnce: Set<String> = []

    init(enabled: Bool = UITestConfig.environment["HERDR_MOCK_GRAM_MARK_READ_FAIL"] == "1") {
        self.enabled = enabled
    }

    func shouldRefuse(_ id: String) -> Bool {
        guard enabled, !id.isEmpty else { return false }
        return lock.withLock { failedOnce.insert(id).inserted }
    }

    func reset() { lock.withLock { failedOnce = [] } }
}

/// `HERDR_MOCK_GRAM_WARM_ARRIVAL=1` gate: serves an all-read head list on the first visit,
/// then delays the second head list by 400 ms and serves 7 new unread messages so tests
/// exercise a warm/cached open where live unread rows arrive after the feed landed on 0 unread.
final class GramWarmArrivalGate: @unchecked Sendable {
    enum Stage { case initialRead, delayedArrival, arrived }
    private let lock = NSLock()
    let isEnabled: Bool
    private var headLists = 0

    init(enabled: Bool = UITestConfig.environment["HERDR_MOCK_GRAM_WARM_ARRIVAL"] == "1") {
        self.isEnabled = enabled
    }

    func nextStage() -> Stage {
        lock.withLock {
            headLists += 1
            if headLists == 1 { return .initialRead }
            if headLists == 2 { return .delayedArrival }
            return .arrived
        }
    }

    func reset() { lock.withLock { headLists = 0 } }
}

/// `HERDR_MOCK_GRAM_BOTTOM_ARRIVAL=1` gate: serves an all-read head list on the first head
/// poll (so the feed opens pinned at the bottom), then serves 4 new unread caption+MP3
/// messages on the second and subsequent head polls without requiring any user scroll.
/// With `HERDR_MOCK_GRAM_BOTTOM_ARRIVAL_MANUAL=1`, arrivals stay held until `release()` is
/// called by the fixture control.
final class GramBottomArrivalGate: @unchecked Sendable {
    private let lock = NSLock()
    let isEnabled: Bool
    private var headLists = 0
    private var released = false

    init(enabled: Bool = UITestConfig.environment["HERDR_MOCK_GRAM_BOTTOM_ARRIVAL"] == "1") {
        self.isEnabled = enabled
    }

    func release() {
        lock.withLock { released = true }
    }

    func nextPollHasArrivals() -> Bool {
        let manual = MockTransport.gramBottomArrivalManual
        return lock.withLock {
            headLists += 1
            if manual { return released }
            return headLists >= 2
        }
    }

    func reset() {
        lock.withLock {
            headLists = 0
            released = false
        }
    }
}

/// The mock daemon's read state: the ids `gram.mark_read` marked, which later `gram.list`
/// answers report read (`MockTransport.applyingOwnerReads`), plus what
/// `HERDR_MOCK_GRAM_HOLD_POLL` needs to hold a poll across the next mark.
final class GramOwnerReads: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Set<String> = []
    private var marks = 0
    private var headLists = 0

    var ids: Set<String> { lock.withLock { stored } }

    func markRead(_ id: String) {
        lock.withLock {
            stored.insert(id)
            marks += 1
        }
    }

    /// The page's first head list answers at once. Every later one (a poll, a Refresh)
    /// waits up to 4 s for the next `markRead`; when one comes, it answers a second after
    /// it, past the end of a Read-all pass.
    func holdPastNextRead() async {
        let (first, marksBefore) = lock.withLock { () -> (Bool, Int) in
            headLists += 1
            return (headLists == 1, marks)
        }
        guard !first else { return }
        let deadline = Date().addingTimeInterval(4)
        while lock.withLock({ marks }) == marksBefore {
            guard Date() < deadline else { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
    }

    func reset() {
        lock.withLock {
            stored = []
            marks = 0
            headLists = 0
        }
    }
}

/// The `gram.get_file` calls MockTransport answered, counted per message id. Read through
/// `MockTransport.gramGetFileSummary`.
final class GramGetFileRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String: Int] = [:]

    var counts: [String: Int] { lock.withLock { stored } }

    func record(_ id: String) {
        lock.withLock { stored[id, default: 0] += 1 }
    }

    func reset() { lock.withLock { stored = [:] } }
}

/// The paged Gram mock's server side (`HERDR_MOCK_GRAM_PAGED=1`): how many older pages it
/// has served, so a head poll answers with everything the client has loaded, and how many
/// older-page requests (`before_id`) it answered, for GramView's DEBUG `gram-list-pages`
/// probe (a search must not fetch history the reader did not ask for).
final class GramPagingMock: @unchecked Sendable {
    static let shared = GramPagingMock()
    private let lock = NSLock()
    private var servedPages = 0
    private var requests = 0

    var depth: Int { lock.withLock { servedPages } }
    var pageRequests: Int { lock.withLock { requests } }

    func served(_ page: Int) {
        lock.withLock {
            servedPages = max(servedPages, page)
            requests += 1
        }
    }

    func reset() {
        lock.withLock {
            servedPages = 0
            requests = 0
        }
    }
}

extension MockTransport {
    /// A UI test reusing the app (UITestReset): the mock daemon's process-wide state as a
    /// fresh launch has it. What a transport value holds itself (GramPostFailureCounter's
    /// budget) starts over with the new transport the rebuilt tree makes.
    static func resetForUITest() {
        gramPostRecorder.reset()
        gramGetFileRecorder.reset()
        gramOwnerReads.reset()
        gramListFailures.reset()
        gramMarkReadFailures.reset()
        gramWarmArrival.reset()
        gramBottomArrival.reset()
        GramPostFailureCounter.resetForUITest()
        GramPagingMock.shared.reset()
    }
}

/// The roster stress fixture's arm control. Its accessibility value says whether
/// the arm action actually ran, so the UI test can confirm the precondition it depends
/// on instead of finding a dropped tap only as a missing deferred row much later.
struct RosterStressArmControl: View {
    let driver: RosterStressDriver
    @State private var armed = false

    var body: some View {
        Button {
            driver.arm()
            armed = true
        } label: {
            Color.clear.frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Arm roster refresh stress")
        .accessibilityValue(armed ? "armed" : "idle")
        .accessibilityIdentifier("roster-stress-arm")
    }
}

/// Keeps the precondition roster stable, then starts changing row count, row status and
/// sections only after a real scroll begins. Active-scroll snapshots contain a deferred
/// marker and an actual phase-dependent roster row, then polling blocks once the gesture
/// is idle. Those changes can reach the screen only through pending-snapshot promotion.
/// If the app changes its displayed snapshot while scrolling, a distinct violation row
/// makes that mutant fail the receipt.
final class RosterStressDriver: @unchecked Sendable {
    private let lock = NSLock()
    private var scrollRefreshCount = 0
    private var armed = false
    private var scrollingActive = false
    private var deferredServed = false
    private var publishedWhileScrolling = false
    private var violationServed = false
    private var eagerStackVisible = false

    func recordScrolling(_ scrolling: Bool) {
        lock.withLock { scrollingActive = armed && scrolling }
    }

    func arm() {
        lock.withLock { armed = true }
    }

    func recordEagerStackVisible() {
        lock.withLock { eagerStackVisible = true }
    }

    func recordRosterPublication(whileScrolling: Bool) {
        guard whileScrolling else { return }
        lock.withLock { publishedWhileScrolling = true }
    }

    func nextAgentList() async throws -> String {
        let responseState: (
            phase: Int,
            includesDeferred: Bool,
            includesViolation: Bool,
            includesEagerReceipt: Bool
        )? = lock.withLock {
            if deferredServed, !scrollingActive {
                guard publishedWhileScrolling, !violationServed else { return nil }
                violationServed = true
                return (
                    (scrollRefreshCount % 2) + 1,
                    false,
                    true,
                    eagerStackVisible
                )
            }
            guard scrollingActive else {
                // No 50 ms churn before the first gesture. Repeated responses are
                // byte-equivalent and receiveRoster equality-gates them, so cold
                // layout is a precondition rather than a second stress scenario.
                return (0, false, false, eagerStackVisible)
            }
            scrollRefreshCount += 1
            deferredServed = true
            return (
                (scrollRefreshCount % 2) + 1,
                true,
                publishedWhileScrolling,
                eagerStackVisible
            )
        }
        guard let responseState else {
            try await Task.sleep(nanoseconds: 300_000_000_000)
            return MockWireFixtures.agentList
        }

        let phase = responseState.phase
        let count: Int
        switch phase {
        case 0: count = 80
        case 1: count = 82
        default: count = 81
        }
        var agents: [[String: Any]] = (0..<count).map { index in
            let statusIndex = (index + phase) % 3
            let status = ["blocked", "working", "idle"][statusIndex]
            return [
                "pane_id": String(format: "stress:p%03d", index),
                "name": String(format: "stress-agent-%03d", index),
                "agent": "claude",
                "agent_status": status,
                "cwd": "/root/stress",
                "terminal_title_stripped": "refreshing roster while scrolling",
                "account": "acc-claude-1",
                "last_completed_turn": ["completed_unix_ms": 2_000_000_000_000 - index - phase],
            ]
        }
        agents.append([
            "pane_id": "stress:top",
            "name": "scroll-top-marker",
            "agent": "claude",
            "agent_status": "blocked",
            "cwd": "/root/stress",
            "terminal_title_stripped": "must move off screen",
            "last_completed_turn": ["completed_unix_ms": 2_000_000_000_002],
        ])
        agents.append([
            "pane_id": "stress:bottom",
            "name": "scroll-bottom-marker",
            "agent": "claude",
            // The Idle section starts collapsed. Keep this marker at the bottom of
            // the expanded Working section so the UI test can prove displacement.
            "agent_status": "working",
            "cwd": "/root/stress",
            "terminal_title_stripped": "must become visible",
            "last_completed_turn": ["completed_unix_ms": 1],
        ])
        agents.append([
            "pane_id": "stress:phase",
            "name": phase == 0
                ? "stable-pre-scroll-phase-marker"
                : "scroll-refresh-phase-\(phase)-marker",
            "agent": "claude",
            "agent_status": phase == 0 ? "blocked" : "working",
            "cwd": "/root/stress",
            "terminal_title_stripped": "actual generated roster phase",
            "last_completed_turn": ["completed_unix_ms": 2_000_000_000_001],
        ])
        if responseState.includesDeferred {
            agents.append([
                "pane_id": "stress:deferred",
                "name": "deferred-refresh-marker",
                "agent": "claude",
                "agent_status": "blocked",
                "cwd": "/root/stress",
                "terminal_title_stripped": "must be promoted after scrolling",
                "last_completed_turn": ["completed_unix_ms": 2_000_000_000_003],
            ])
        }
        if responseState.includesViolation {
            agents.append([
                "pane_id": "stress:coalescing-violation",
                "name": "coalescing-violation-marker",
                "agent": "claude",
                "agent_status": "blocked",
                "cwd": "/root/stress",
                "terminal_title_stripped": "roster published while scrolling",
                "last_completed_turn": ["completed_unix_ms": 2_000_000_000_004],
            ])
        }
        if responseState.includesEagerReceipt {
            agents.append([
                "pane_id": "stress:eager-stack",
                "name": "eager-stack-marker",
                "agent": "claude",
                "agent_status": "blocked",
                "cwd": "/root/stress",
                "terminal_title_stripped": "eager roster stack is active",
                "last_completed_turn": ["completed_unix_ms": 2_000_000_000_005],
            ])
        }
        let payload: [String: Any] = [
            "id": "mock",
            "result": ["type": "agent_list", "agents": agents],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            return MockWireFixtures.agentList
        }
        return text
    }
}

/// Stand-in for a daemon that windows history into its keyframes (herdr#301). `agent.read`
/// has no history; every history read (agent.read, source=recent) is counted in `reads`.
///
/// By default (`keyframehistory`, the reconnect receipt) the FIRST `pane.stream` delivers a
/// screen-only keyframe and then ends — a dropped stream the app must reconnect in place (no
/// remount, no backfill). Every later stream's keyframe carries 300 numbered history rows in
/// `history_b64`, so scrollback can only come from the reconnect's keyframe.
///
/// With `historyFromFirstKeyframe` (`keyframehistoryread`, the redundant-read receipt) every
/// keyframe carries the history and the first stream stays open, as on a current server, and
/// each history read is held for `heldReadNanos` before it answers. `reads` then shows whether
/// the app cancelled the read once the first keyframe arrived, or let it run to its answer.
final class KeyframeHistoryDriver: @unchecked Sendable {
    /// Counts of history reads: requested, answered, and cancelled while held.
    final class ReadLog: @unchecked Sendable {
        private let lock = NSLock()
        private var requested = 0, answered = 0, cancelled = 0

        fileprivate func requestedOne() { lock.withLock { requested += 1 } }
        fileprivate func answeredOne() { lock.withLock { answered += 1 } }
        fileprivate func cancelledOne() { lock.withLock { cancelled += 1 } }

        var summary: String {
            lock.withLock { "requested=\(requested) answered=\(answered) cancelled=\(cancelled)" }
        }
    }

    /// Process-wide, like the gram mock's call logs: the mock view may rebuild its transport.
    static let reads = ReadLog()
    /// Shorter than the app's 6 s backfill timeout, whose expiry also cancels the read: a read
    /// cancelled while held was cancelled by something other than that timeout.
    static let heldReadNanos: UInt64 = 3_000_000_000

    private let historyFromFirstKeyframe: Bool
    private let lock = NSLock()
    private var opens = 0

    init(historyFromFirstKeyframe: Bool = false) {
        self.historyFromFirstKeyframe = historyFromFirstKeyframe
    }

    /// Answers an `agent.read`. Only source=recent is the backfill's history read.
    func read(_ requestLine: String) async throws -> String {
        guard requestLine.contains(#""source":"recent""#) else { return MockWireFixtures.agentRead }
        Self.reads.requestedOne()
        if historyFromFirstKeyframe {
            do {
                try await Task.sleep(nanoseconds: Self.heldReadNanos)
            } catch {
                Self.reads.cancelledOne()
                throw error
            }
        }
        Self.reads.answeredOne()
        return MockWireFixtures.agentRead
    }

    func stream() -> AsyncThrowingStream<String, Error> {
        let attempt: Int = lock.withLock {
            opens += 1
            return opens
        }
        let history = historyFromFirstKeyframe || attempt > 1
        return AsyncThrowingStream { continuation in
            continuation.yield(MockWireFixtures.paneStreamAck)
            continuation.yield(Self.resetFrame(history: history))
            if !history {
                // Dropped: the app's in-place reconnect must recover the history.
                continuation.finish()
                return
            }
            let pings = MockTransport.keepAlive(continuation)
            continuation.onTermination = { _ in pings.cancel() }
        }
    }

    /// Varied rows (like the backfill fixture) so distinct regions of history render
    /// visibly differently and a scroll moves pixels; cursor hidden so frames are static.
    private static func resetFrame(history: Bool) -> String {
        let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf"]
        var past = ""
        if history {
            for n in 1...300 {
                let pad = String(repeating: "=", count: (n * 7) % 30)
                past += "\u{1b}[3\(1 + n % 6)mhistory \(n) \(words[n % words.count]) \(pad)\u{1b}[0m\r\n"
            }
        }
        var screen = "\u{1b}[?25l"
        for n in 1...8 { screen += "live row \(n)\r\n" }
        screen += "$ "
        var object: [String: Any] = [
            "stream": "pane.bytes", "frame": "reset", "seq": 0, "epoch": 7, "cols": 80, "rows": 24,
            "data_b64": Data(screen.utf8).base64EncodedString(),
        ]
        if history { object["history_b64"] = Data(past.utf8).base64EncodedString() }
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// DEBUG receipt for the redundant-history-read test: `KeyframeHistoryDriver.reads` as the
/// label of `keyframe-history-reads`, refreshed while the mock pane is up.
struct KeyframeHistoryReadProbe: View {
    @State private var summary = KeyframeHistoryDriver.reads.summary

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityIdentifier("keyframe-history-reads")
            .accessibilityLabel(summary)
            .task {
                while !Task.isCancelled {
                    let now = KeyframeHistoryDriver.reads.summary
                    if now != summary { summary = now }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
    }
}

/// Stand-in for a `pane_history` daemon (terminal history paging). The pane's whole history
/// is rows `older 1` ... `older 2300`; the keyframe carries the newest 300 of them with a
/// `history_cursor` for row 2001, and `pane.history` serves the rows above any cursor, a page
/// at a time, down to row 1 (null cursor). Every page is held for `heldPageNanos` so the
/// loading capsule stays on screen long enough for a UI test polling it every 0.1 s after the
/// request to see it. Each request's cursor is logged in order, so a test can tell whether the
/// app chained the cursors it was given.
/// `HERDR_MOCK_HISTORY_KEYFRAME_ROWS` shortens the keyframe's history (a pane within a screen
/// of the top of its history, which pages on request rather than by itself).
final class HistoryPagingDriver: @unchecked Sendable {
    final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var cursors: [String] = []

        fileprivate func requested(_ cursor: String) { lock.withLock { cursors.append(cursor) } }

        /// "requests=N cursors=a,b,…".
        var summary: String {
            lock.withLock { "requests=\(cursors.count) cursors=\(cursors.joined(separator: ","))" }
        }
    }

    static let requests = RequestLog()
    static let totalRows = 2300
    static let keyframeRows =
        UITestConfig.environment["HERDR_MOCK_HISTORY_KEYFRAME_ROWS"].flatMap(Int.init) ?? 300
    static let heldPageNanos: UInt64 = 2_000_000_000
    /// The mock pane's terminal, for `scrollToTop`. Every DEBUG attach registers; only this
    /// mock keeps it.
    @MainActor private static weak var terminal: UIScrollView?

    @MainActor static func register(_ view: UIScrollView) {
        guard ScreenshotMock.mode == .historyPaging else { return }
        terminal = view
    }

    /// Puts the terminal at the top of its scrollback the way a Mac wheel or trackpad scroll
    /// can: an offset write with no drag and no deceleration behind it.
    @MainActor static func scrollToTop() {
        terminal?.setContentOffset(.zero, animated: false)
    }

    private static func row(_ n: Int) -> String {
        let pad = String(repeating: "-", count: (n * 7) % 30)
        return "\u{1b}[3\(1 + n % 6)molder \(n) \(pad)\u{1b}[0m"
    }

    /// Answers a `pane.history` request line.
    func page(_ requestLine: String) async throws -> String {
        let object = (try? JSONSerialization.jsonObject(with: Data(requestLine.utf8))) as? [String: Any]
        let params = object?["params"] as? [String: Any]
        let cursor = params?["cursor"] as? String ?? ""
        let lines = params?["lines"] as? Int ?? 500
        Self.requests.requested(cursor)
        try await Task.sleep(nanoseconds: Self.heldPageNanos)
        guard cursor.hasPrefix("hc-"), let above = Int(cursor.dropFirst(3)), above >= 1 else {
            return #"{"id":"mock","error":{"code":"history_cursor_expired","message":"history cursor expired"}}"#
        }
        let first = max(1, above - lines)
        let rows = (first..<above).map(Self.row).joined(separator: "\r\n")
        let result: [String: Any] = [
            "type": "pane_history", "pane_id": "w1:p1",
            "history_b64": Data(rows.utf8).base64EncodedString(),
            "rows": above - first,
            "cursor": first > 1 ? "hc-\(first)" : NSNull(),
        ]
        let data = (try? JSONSerialization.data(withJSONObject: ["id": "mock", "result": result])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    func stream() -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(MockWireFixtures.paneStreamAck)
            continuation.yield(Self.resetFrame())
            let pings = MockTransport.keepAlive(continuation)
            continuation.onTermination = { _ in pings.cancel() }
        }
    }

    private static func resetFrame() -> String {
        let oldestSent = totalRows - keyframeRows + 1
        let past = (oldestSent...totalRows).map(row).joined(separator: "\r\n") + "\r\n"
        var screen = "\u{1b}[?25l"
        for n in 1...8 { screen += "live row \(n)\r\n" }
        screen += "$ "
        let object: [String: Any] = [
            "stream": "pane.bytes", "frame": "reset", "seq": 0, "epoch": 7, "cols": 80, "rows": 24,
            "data_b64": Data(screen.utf8).base64EncodedString(),
            "history_b64": Data(past.utf8).base64EncodedString(),
            "history_cursor": "hc-\(oldestSent)",
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// DEBUG receipt for the history-paging test: `HistoryPagingDriver.requests` as the label of
/// `history-paging-requests`, refreshed while the mock pane is up, and the
/// `history-scroll-top` action (see `HistoryPagingDriver.scrollToTop`).
struct HistoryPagingProbe: View {
    @State private var summary = HistoryPagingDriver.requests.summary

    var body: some View {
        HStack(spacing: 0) {
            Color.clear
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityIdentifier("history-paging-requests")
                .accessibilityLabel(summary)
            Button("top") { HistoryPagingDriver.scrollToTop() }
                .font(.caption2)
                .accessibilityIdentifier("history-scroll-top")
        }
        .task {
            while !Task.isCancelled {
                let now = HistoryPagingDriver.requests.summary
                if now != summary { summary = now }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }
}

/// Stateful stand-in for a Claude-Code pane in the `ccscroll` UI test. It puts the REAL
/// SwiftTerm view into MOUSE-MODE on the normal buffer (see `attach`), then —
/// each time the app SENDS it an SGR wheel event (`ESC[<64`/`<65`, proof the finger-drag
/// was translated to wheel for a mouse-mode agent) — redraws the screen shifted by a few
/// lines, standing in for Claude Code scrolling its own viewport. So the XCUITest proves
/// the whole path: drag → app emits SGR wheel → rendered content moves. If the app fails
/// to emit wheel (the bug), no redraw happens and the screenshots stay identical → FAIL.
final class CCScrollDriver: @unchecked Sendable {
    static let shared = CCScrollDriver()

    private let lock = NSLock()
    private var cont: AsyncThrowingStream<String, Error>.Continuation?
    private var seq: UInt64 = 1
    private var offset = 0            // 0 = newest window (bottom); grows toward older

    /// Called when `pane.stream` opens: keep the continuation, turn on mouse tracking on
    /// the NORMAL (main) buffer, and render the initial window.
    ///
    /// Deliberately NOT the alternate screen: on the alt buffer the OLD gate
    /// (`guard isCurrentBufferAlternate`) already passed, so an alt seed couldn't prove
    /// the new `|| mouseMode != .off` branch is what makes a mouse-mode agent scrollable
    /// (reviewer HIGH). Seeding mouse-mode on the NORMAL buffer exercises exactly the new
    /// branch AND the isScrollEnabled toggle — and would be RED on the old alt-only gate
    /// (a normal-buffer drag returned early → no wheel → static).
    func attach(_ c: AsyncThrowingStream<String, Error>.Continuation) {
        lock.lock(); cont = c; offset = 0; lock.unlock()
        // ?1000h+?1006h mouse tracking (SGR), like Claude Code · ?25l hide cursor. NO
        // ?1049h — stays on the normal buffer so `isCurrentBufferAlternate == false`.
        let body = "\u{1b}[?1000h\u{1b}[?1006h\u{1b}[?25l" + renderWindow()
        c.yield(resetFrame(body))
    }

    /// Inspect an outgoing request; if it carries an SGR wheel event, scroll + redraw.
    func received(_ requestLine: String) {
        let up = requestLine.contains("[<64")      // wheel-up → older content
        let down = requestLine.contains("[<65")    // wheel-down → newer content
        guard up || down else { return }
        lock.lock()
        offset = max(0, min(offset + (up ? 4 : -4), 170))
        let frame = dataFrame(renderWindow())
        let c = cont
        lock.unlock()
        c?.yield(frame)
    }

    /// A 24-row window into a 200-line virtual transcript at the current `offset`,
    /// cleared + home-positioned so each redraw fully repaints the visible screen.
    /// Each row is a FULL-WIDTH band of a character keyed to its line number, so a
    /// scroll (window shift) changes most pixels on screen — a subtle number-only tweak
    /// would fall under the test's pixel-diff threshold even when the scroll DID happen.
    private func renderWindow() -> String {
        var s = "\u{1b}[H\u{1b}[2J"
        let top = max(1, 200 - 24 - offset)
        for i in 0..<24 {
            let n = top + i
            let fill = Character(UnicodeScalar(UInt8(65 + (n % 26))))   // A..Z by line number
            s += String(format: "CC%03d ", n) + String(repeating: fill, count: 60) + "\r\n"
        }
        return s
    }

    private func resetFrame(_ body: String) -> String {
        let b64 = Data(body.utf8).base64EncodedString()
        return "{\"stream\":\"pane.bytes\",\"frame\":\"reset\",\"seq\":0,\"epoch\":7,\"cols\":80,\"rows\":24,\"data_b64\":\"\(b64)\"}"
    }
    private func dataFrame(_ body: String) -> String {
        let b64 = Data(body.utf8).base64EncodedString()
        let s = seq; seq += 1
        return "{\"stream\":\"pane.bytes\",\"frame\":\"data\",\"seq\":\(s),\"epoch\":7,\"data_b64\":\"\(b64)\"}"
    }
}
#endif
