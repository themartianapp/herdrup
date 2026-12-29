#if DEBUG
import HerdrKit
import SwiftUI
import UIKit

/// UI tests that share one mock and one environment reuse the running app instead of
/// relaunching it for every test (about 5 s a launch: XCUITest's automation session, ending
/// the previous app, waiting for idle). Between two such tests the test posts the Darwin
/// notification `UITestNotification.reset(token:)`, and this puts the app back where a fresh launch
/// starts. Not a URL: XCUITest's `open(_:)` takes as long as a launch (4.5 s in #1053's
/// first pilot run), a notification next to nothing.
///
/// 1. The keyboard closes and UIKit presentations are dismissed. Then the whole view tree
///    goes away (`UITestResetHost` draws nothing), so every `@State` and `@StateObject` dies
///    and every view's `.task` (the Gram page's 6 s head poll) is cancelled.
/// 2. After a short settle, so mock answers already in flight land before the reset rather
///    than after it, the terminal fixture is drained and swapped for a fresh one
///    (`TerminalInteractionHarness.resetForUITest`, terminal mocks only; see "Terminal
///    holders" below). While it drains, the generation probe's value reads `draining`, so a
///    test holding that work can tell the drain has started. If its work does not drain in
///    time the reset stops right there: the
///    tree stays down, the generation does not move, and the probe reads
///    `<token>:<generation>@<digest>:dirty <what was still running>`, so the waiting test fails
///    rather than run on a dirty app (fail closed). Then the configuration the test left in
///    the simulator's shared resources directory (`UITestNotification.Config`) becomes
///    `UITestConfig.environment`; one missing, unreadable or for another generation fails
///    closed the same way (`:dirty bad-config ...`). Then every process-lifetime holder
///    a test can change is reset (`holders`), and the launch-time resets run again
///    (`launchResets`).
/// 3. The tree is built again under a new identity, and the generation probe
///    (`uitest-generation`, label `<token>:<generation>@<digest of the configuration>`) moves
///    on. The test acts only once it reads the new value with the digest of the configuration
///    it sent (XCUIApplication.reused, HerdrUITests/Support/Launch.swift).
///
/// Only in DEBUG builds, only in a mock run (`ScreenshotMock.mode`), and only when the test
/// launched the app with `HERDR_UITEST_REUSE=<token>`: a dev build on a real host, or any
/// other test, never sees the probe or listens. The notification's name carries the token,
/// so a test can reset only the app it launched, never another job's on the same Mac.
///
/// A holder missing here leaks one test's state into the next. GramTests'
/// testReuseResetMatchesAFreshLaunch dirties every holder below and checks the probes read
/// as on a fresh launch; TerminalControlTests' testResetLeavesNoTerminalState does the same
/// for the terminal fixture.
///
/// TERMINAL HOLDERS: every singleton or process-lifetime value the terminal fixture's path
/// touches (TerminalInteractionRoot, LiveTerminalView, the composer), and whether a reset
/// resets it.
///
/// | Holder | Reset | Why |
/// |---|---|---|
/// | `TerminalInteractionHarness.driver` (root mock driver, its pane children, their streams and tickers) | YES, replaced | Counts every input, claim, upload and prompt; the old tree's transports keep the old instance, so late work lands there. |
/// | Old driver's open streams, requests in flight, `.delayed`/`.afterResponse` resizes | YES, drained | Counted on the driver (`outstanding`); the reset waits for zero, bounded, and fails closed. |
/// | A dismantled pane's geometry release (`lock:false`), from its start | YES, drained | Counted by `LiveTerminalView.Coordinator.geometryReleasesRunning` until sent or skipped; a late one would make the next mount wait for it. |
/// | `TerminalInteractionHarness.shared` fits, natural panes, committed fits, stability, sweep journal and its timer, drop-target count, registered panes | YES | Per-run fixture state the probe reports; registered panes must already be gone (each unregisters in `stop()`). |
/// | Fixture tasks (`reply-dictation`, `bounce`, `keyboard-show-live`) | YES, cancelled and drained | Dictation would post into the next test's reply field. Each removes itself when it ends. |
/// | `TerminalInteractionDriver.gate` (a test's hold on resize replies) | NO | Released by the test that held it, and again in its teardown so a test that stops early cannot leave it held; a reset with a held resize cannot drain and fails closed, and a fresh launch starts released. |
/// | `KeyboardSpacerBox.height` (the fixture keyboard) | YES | `keyboard-show` leaves 220 pt that would squeeze the next pane. |
/// | `TypingLatencyRecorder.shared` | YES | Process-wide samples and keys in flight from typed input. |
/// | `MockTransport` recorders, `GramPostFailureCounter` | YES (`holders`) | Already reset for GramTests. |
/// | `LiveTerminalView` coordinator geometry generation / release registry | NO | Per pane id; the old releases are drained above, so their entries are done. |
/// | `TerminalInteractionDriver.activity`, `echoDelayNanos`, other static lets | NO | Immutable for the process (environment or a fixed observer). |
/// | `UITestMotion.off` (`HERDR_NO_ANIMATIONS`) | NO | Read once at launch; part of the reuse key, so a different value launches fresh. |
/// | `AppActivity` | NO | Mirrors the app's real foreground state; a test that left the app inactive gets a fresh launch. |
/// | Pasteboard, temporary files | NO | System-owned; a relaunch does not clear them either. |
/// | `ContentCache` kept terminal screen | NO | The fixture's `HerdrClient` has no content cache, so nothing is kept or shown. |
/// | `ChatPreference` session choice, `MuteStore`, `PushCenter`, `LiveActivityController`, `TypingLatencyContext`, `ServerUpdateModel` | NO | Never written by the terminal fixture's tests (no session, host or push in the mock root); `TypingLatencyContext` only labels the network. |
/// | `@AppStorage` font, zoom, echo, classic-prompt and sidebar keys, `hasSeenGesturesHelp` | NO | No terminal test changes them; a relaunch would keep them too. |
@MainActor
final class UITestReset: ObservableObject {
    static let shared = UITestReset()

    /// The launch's `HERDR_UITEST_REUSE` token, or nil when this run does not reuse.
    nonisolated static let token: String? = {
        guard ScreenshotMock.mode != nil else { return nil }
        let token = UITestConfig.environment["HERDR_UITEST_REUSE"] ?? ""
        return token.isEmpty ? nil : token
    }()

    /// Whether tests rebuild the tree inside this run, so the app needs the resettable root
    /// (`UITestReuseApp`): a launch with a reuse token, or the host of `HerdrInAppTests`.
    nonisolated static var usesResettableRoot: Bool { token != nil || UITestConfig.hostsInAppTests }

    // The notifications' names: `UITestNotification` (App/UITestNotifications.swift), compiled
    // into HerdrUITests too.

    /// Whether the tree is down for a reset.
    @Published private(set) var resetting = false
    /// The tree's identity: a new value builds it from scratch.
    @Published private(set) var rootID = UUID()
    /// Resets finished since launch; the probe's value.
    @Published private(set) var generation = 0
    /// True while the terminal fixture's work is being drained (`TerminalInteractionHarness
    /// .resetForUITest`). The probe's value, so a test holding that work in flight acts only
    /// once the drain has really started.
    @Published private(set) var draining = false
    /// Why the last reset stopped before rebuilding the tree (the terminal fixture still had
    /// work running), or nil. Shown on the probe so the test launches fresh at once.
    @Published private(set) var failure: String?
    /// Whether a reset is under way (from the notification to the new generation).
    private var running = false

    private init() {}

    /// In a reusing run, starts listening for the reset notification and the resize gate's
    /// (HerdrApp.init).
    static func listen() {
        guard let token else { return }
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(
            center, Unmanaged.passUnretained(shared).toOpaque(),
            { _, _, _, _, _ in Task { @MainActor in await UITestReset.shared.reset() } },
            UITestNotification.reset(token: token) as CFString, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(
            center, Unmanaged.passUnretained(shared).toOpaque(),
            { _, _, _, _, _ in TerminalInteractionDriver.gate.hold() },
            UITestNotification.gate(.hold, token: token) as CFString, nil, .deliverImmediately)
        CFNotificationCenterAddObserver(
            center, Unmanaged.passUnretained(shared).toOpaque(),
            { _, _, _, _, _ in TerminalInteractionDriver.gate.release() },
            UITestNotification.gate(.release, token: token) as CFString, nil, .deliverImmediately)
    }

    /// What a mock launch resets before the first view exists (HerdrApp.init) and every
    /// reset repeats.
    static func launchResets() {
        guard ScreenshotMock.mode != nil else { return }
        // No downloaded gram files, so what a test sees (the image card's fetched preview)
        // comes from this run's canned replies, not an earlier one's. Bumps the downloads'
        // epoch too, so a download still in flight cannot write into the next test.
        GramView.Downloads.invalidate()
        // The default column width, so one test's choice can't leak into the next, unless
        // `HERDR_MOCK_COLUMN_WIDTH=keep` (a relaunch checking the width is remembered).
        if UITestConfig.environment["HERDR_MOCK_COLUMN_WIDTH"] != "keep" {
            UserDefaults.standard.removeObject(forKey: ConversationColumnWidth.storageKey)
        }
        // Simple view is the default; reset per test unless `HERDR_MOCK_CHAT_SHOW_DETAILS=keep`.
        if UITestConfig.environment["HERDR_MOCK_CHAT_SHOW_DETAILS"] != "keep" {
            let showDetails = UITestConfig.environment["HERDR_MOCK_CHAT_SHOW_DETAILS"] == "1"
                || UITestConfig.environment["HERDR_MOCK_CHAT_SHOW_DETAILS"] == "true"
            UserDefaults.standard.set(showDetails, forKey: ChatPreference.showDetailsKey)
        }
        // Folding agent messages is the default; reset per test unless `HERDR_MOCK_CHAT_FOLD_AGENTS=keep`.
        if UITestConfig.environment["HERDR_MOCK_CHAT_FOLD_AGENTS"] != "keep" {
            if let raw = UITestConfig.environment["HERDR_MOCK_CHAT_FOLD_AGENTS"] {
                UserDefaults.standard.set(raw == "1" || raw == "true", forKey: ChatPreference.foldAgentMessagesKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ChatPreference.foldAgentMessagesKey)
            }
        }
        // Every UI test starts with the sidebar shown and unpinned: both are saved, and a
        // collapsed v3 sidebar is fully off screen, so one test that hid it would hide the roster
        // and the section buttons from every later test on the same simulator.
        UserDefaults.standard.removeObject(forKey: TerminalHomeView.sidebarMinimizedKey)
        UserDefaults.standard.removeObject(forKey: TerminalHomeView.sidebarPinnedKey)
        // No prompts sent and no star card answered, unless `HERDR_MOCK_STAR_PROMPT=keep`.
        GitHubStarPrompt.resetForMockLaunch(UITestConfig.environment, in: .standard)
        // The default voice shortcut (⇧⌘Space), so a recorded one can't leak into the next test.
        VoiceKeyboardShortcutStore.shared.resetForMockLaunch()
    }

    /// Every holder that outlives the view tree and that a test can change. A fresh process
    /// starts each of these empty; a reused one must be emptied here. The decoded image
    /// thumbnails go with `launchResets` (Downloads.invalidate). Not here: the parse caches
    /// (ChatMarkdownCache, ChatInline, GramInline, ChatSVG), whose entries are a pure function
    /// of their key, so a hit draws what a miss would.
    private static func holders() {
        GramInboxStore.shared.resetForUITest()
        SavedGramStore.shared.resetForUITest()
        MockTransport.resetForUITest()
        GramRowRenders.reset()
        MermaidRenderer.shared.resetForUITest()
        CopiedCommandReceipt.shared.resetForUITest()
        TypingLatencyRecorder.shared.reset()
        WaitTimesRecorder.shared.reset()
        GuestPushCenter.shared.resetForUITest()
        // Chat's per-pane memory for this run of the app: the switch position and the open
        // tools panel, both forgotten by a relaunch.
        ChatPreference.resetForUITest()
        ChatToolsMemory.resetForUITest()
        SidePanelMemory.resetForUITest()
        GitmootMessagesForUITest.reset()
        DictationRecoveryStore.shared.resetForUITest()
        SharedMachinesStore.shared.resetForUITest()
        GuestInviteRouter.shared.resetForUITest()
        McpConnectRouter.shared.resetForUITest()
    }

    /// In-process reset for app-hosted UI tests (`HerdrInAppTests`): runs the exact same
    /// teardown, drain, `UITestConfig.apply`, holder reset, `launchResets` and tree rebuild
    /// as the Darwin-notification path, passing `environment` directly in memory.
    /// Returns nil on success, or the failure reason when the reset stopped closed.
    func resetInProcess(environment: [String: String]) async -> String? {
        let config = UITestNotification.Config(generation: generation + 1, environment: environment)
        return await performReset { (config, nil) }
    }

    private func reset() async {
        _ = await performReset(next: nextConfig)
    }

    private func performReset(next: () -> (config: UITestNotification.Config?, problem: String?)) async -> String? {
        guard !running else { return "reset already running" }
        running = true
        defer { running = false }
        // Close the keyboard and what is presented while the tree that presented it is still
        // there, and wait for it (at most 2 s) by looking, not by a dismissal completion.
        // #1053's first pilot run hung in the reset after tests that left a sheet or menu
        // open, the tree having been taken down first and the dismissal's completion awaited:
        // most likely SwiftUI's own dismissal of its sheet raced ours, and UIKit drops a
        // dismissal while another is in progress without calling its completion.
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        for window in windows {
            window.endEditing(true)
            window.rootViewController?.presentedViewController?.dismiss(animated: false)
        }
        var waits = 0
        while waits < 20, windows.contains(where: { $0.rootViewController?.presentedViewController != nil }) {
            try? await Task.sleep(nanoseconds: 100_000_000)
            waits += 1
        }
        // The next test's configuration, taken now so the file is gone whatever happens next
        // (a reset that fails closed at the drain would otherwise leave it on the device).
        let next = next()
        resetting = true
        // Let the tree's removal cancel its tasks and the mock's in-flight answers land.
        try? await Task.sleep(nanoseconds: 300_000_000)
        // The terminal fixture's streams, round trips and delayed resizes, counted rather
        // than slept out. Still running at the deadline: stop with the tree down and the
        // generation unchanged (see the type's doc).
        draining = true
        let busy = await TerminalInteractionHarness.resetForUITest()
        draining = false
        if let busy {
            failure = busy
            return busy
        }
        guard let config = next.config else {
            let problem = "bad-config \(next.problem ?? "")"
            failure = problem
            return problem
        }
        UITestConfig.apply(config)
        Self.holders()
        Self.launchResets()
        rootID = UUID()
        failure = nil
        resetting = false
        generation += 1
        return nil
    }

    /// The configuration the test left for this reset, or why there is none to apply. Read
    /// once: the file is removed, so a later reset cannot apply it again.
    private func nextConfig() -> (config: UITestNotification.Config?, problem: String?) {
        guard let token = Self.token, let directory = UITestConfig.sharedDirectory else {
            return (nil, "no shared resources directory")
        }
        let file = UITestNotification.configFile(token: token, in: directory)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let data = try? Data(contentsOf: file) else {
            return (nil, "no file at \(file.path)")
        }
        guard let config = try? JSONDecoder().decode(UITestNotification.Config.self, from: data) else {
            return (nil, "unreadable \(file.lastPathComponent)")
        }
        guard config.generation == generation + 1 else {
            return (nil, "for generation \(config.generation), not \(generation + 1)")
        }
        guard config.environment["HERDR_UITEST_REUSE"] == token else {
            return (nil, "for another app's token")
        }
        return (config, nil)
    }
}

/// The app's root under `UITestReset`: the content, gone while a reset runs and rebuilt
/// under a new identity after it, with the generation probe in a corner. Only
/// `UITestReuseApp` draws it; without a reuse token it is the content alone.
struct UITestResetHost<Content: View>: View {
    private let content: () -> Content
    @ObservedObject private var reset = UITestReset.shared

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        if UITestReset.usesResettableRoot {
            Group {
                if reset.resetting {
                    Color.black.ignoresSafeArea()
                } else {
                    content().id(reset.rootID)
                }
            }
            .overlay(alignment: .topLeading) {
                if let token = UITestReset.token {
                    Color.clear
                        .frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityIdentifier("uitest-generation")
                        .accessibilityLabel(probeLabel(token: token))
                        .accessibilityValue(reset.draining ? UITestNotification.drainingReceipt : "")
                        .allowsHitTesting(false)
                }
            }
        } else {
            content()
        }
    }

    /// `<token>:<generation>@<digest>`, with `:dirty <why>` after it when the last reset failed.
    /// The digest is of the configuration in effect, read here: the generation moves after
    /// every apply, so the probe is redrawn with it.
    @MainActor private func probeLabel(token: String) -> String {
        let digest = UITestNotification.configDigest(UITestConfig.environment)
        return UITestNotification.probeLabel(
            token: token, generation: reset.generation, digest: digest, failure: reset.failure)
    }
}

/// The app a reusing UI test runs (HerdrMain picks it when `UITestReset.token` is set):
/// HerdrApp's launch and URL handling, with RootView under `UITestResetHost`. HerdrApp itself
/// keeps RootView bare, because a layer around it changes how RootView's alerts present.
struct UITestReuseApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        HerdrApp.launch()
    }

    var body: some Scene {
        WindowGroup {
            UITestResetHost { RootView() }
                .onOpenURL(perform: HerdrApp.open)
        }
    }
}
#endif
