#if DEBUG
import HerdrKit
import SwiftUI
import UIKit

/// UI tests that share one mock and one environment reuse the running app instead of
/// relaunching it for every test (about 5 s a launch: XCUITest's automation session, ending
/// the previous app, waiting for idle). Between two such tests the test opens
/// `herdrup://uitest-reset`, and this puts the app back where a fresh launch starts:
///
/// 1. The whole view tree goes away (`UITestResetHost` draws nothing), so every `@State` and
///    `@StateObject` dies and every view's `.task` (the Gram page's 6 s head poll) is
///    cancelled. UIKit presentations are dismissed and the keyboard closes.
/// 2. After a short settle, so mock answers already in flight land before the reset rather
///    than after it, every process-lifetime holder a test can change is reset (`holders`),
///    and the launch-time resets run again (`launchResets`).
/// 3. The tree is built again under a new identity, and the generation probe
///    (`uitest-generation`, label `<token>:<generation>`) moves on. The test acts only once
///    it reads the new value (XCUIApplication.reused, HerdrUITests/Support/Launch.swift).
///
/// Only in DEBUG builds, only in a mock run (`ScreenshotMock.mode`), and only when the test
/// launched the app with `HERDR_UITEST_REUSE=<token>`: a dev build on a real host, or any
/// other test, never sees the probe and ignores the link.
///
/// A holder missing here leaks one test's state into the next. GramTests'
/// testReuseResetMatchesAFreshLaunch dirties every holder below and checks the probes read
/// as on a fresh launch.
@MainActor
final class UITestReset: ObservableObject {
    static let shared = UITestReset()

    /// The launch's `HERDR_UITEST_REUSE` token, or nil when this run does not reuse.
    nonisolated static let token: String? = {
        guard ScreenshotMock.mode != nil else { return nil }
        let token = ProcessInfo.processInfo.environment["HERDR_UITEST_REUSE"] ?? ""
        return token.isEmpty ? nil : token
    }()

    static let link = URL(string: "herdrup://uitest-reset")!

    /// Whether the tree is down for a reset.
    @Published private(set) var resetting = false
    /// The tree's identity: a new value builds it from scratch.
    @Published private(set) var rootID = UUID()
    /// Resets finished since launch; the probe's value.
    @Published private(set) var generation = 0

    private init() {}

    /// Whether `url` is the reset link of a reusing run; if so, starts the reset.
    static func handle(_ url: URL) -> Bool {
        guard token != nil, url.scheme == link.scheme, url.host == link.host else { return false }
        Task { await shared.reset() }
        return true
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
        if ProcessInfo.processInfo.environment["HERDR_MOCK_COLUMN_WIDTH"] != "keep" {
            UserDefaults.standard.removeObject(forKey: ConversationColumnWidth.storageKey)
        }
        // No prompts sent and no star card answered, unless `HERDR_MOCK_STAR_PROMPT=keep`.
        GitHubStarPrompt.resetForMockLaunch(ProcessInfo.processInfo.environment, in: .standard)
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
    }

    private func reset() async {
        guard !resetting else { return }
        resetting = true
        for scene in UIApplication.shared.connectedScenes {
            guard let windows = (scene as? UIWindowScene)?.windows else { continue }
            for window in windows {
                window.endEditing(true)
                if let presented = window.rootViewController?.presentedViewController {
                    await withCheckedContinuation { done in
                        presented.dismiss(animated: false) { done.resume() }
                    }
                }
            }
        }
        // Let the tree's removal cancel its tasks and the mock's in-flight answers land.
        try? await Task.sleep(nanoseconds: 300_000_000)
        Self.holders()
        Self.launchResets()
        rootID = UUID()
        resetting = false
        generation += 1
    }
}

/// The app's root under `UITestReset`: the content, gone while a reset runs and rebuilt
/// under a new identity after it, with the generation probe in a corner. Without a reuse
/// token it is the content alone.
struct UITestResetHost<Content: View>: View {
    private let content: () -> Content
    @ObservedObject private var reset = UITestReset.shared

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        if let token = UITestReset.token {
            Group {
                if reset.resetting {
                    Color.black.ignoresSafeArea()
                } else {
                    content().id(reset.rootID)
                }
            }
            .overlay(alignment: .topLeading) {
                Color.clear
                    .frame(width: 1, height: 1)
                    .accessibilityElement()
                    .accessibilityIdentifier("uitest-generation")
                    .accessibilityLabel("\(token):\(reset.generation)")
                    .allowsHitTesting(false)
            }
        } else {
            content()
        }
    }
}
#endif
