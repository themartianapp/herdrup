#if DEBUG
import CryptoKit
import Foundation

/// The Darwin notifications a reusing UI test posts to the app it launched with `token`
/// (App/UITestReset.swift listens; HerdrUITests/Support/Launch.swift posts). Compiled into
/// both the app and HerdrUITests (project.yml), so the two sides cannot spell a name
/// differently: a one-sided edit used to show up only as a reset timeout. The names carry the
/// token, so a test reaches only the app it launched, never another job's on the same Mac.
enum UITestNotification {
    /// What a test asks of the terminal fixture's resize gate (`TerminalInteractionDriver.gate`).
    enum GateAction: String {
        case hold
        case release
    }

    /// Resets the app (`UITestReset.reset`).
    static func reset(token: String) -> String {
        "com.jerryfane.herdr.uitest-reset.\(token)"
    }

    /// Holds or releases the resize gate.
    static func gate(_ action: GateAction, token: String) -> String {
        "com.jerryfane.herdr.uitest-gate-\(action.rawValue).\(token)"
    }

    /// The other way round: the app's mocked web was asked for the picture file `name`
    /// (`MockWebImageURLProtocol`).
    static func webImageAsked(_ name: String, token: String) -> String {
        "com.jerryfane.herdr.uitest-web-image-\(name).\(token)"
    }

    /// The `uitest-generation` probe's value while a reset drains the terminal fixture
    /// (UITestReset writes it, TerminalControlTests waits for it): one spelling for both sides.
    static let drainingReceipt = "draining"

    /// The configuration a test hands the app it reuses, written before it posts the reset:
    /// the `HERDR_*` launch environment the next test wants, for the reset `generation` it
    /// asks for (the probe's current one plus one). A Darwin notification carries no payload,
    /// so this travels as a file in the simulator's shared resources directory, which every
    /// process of one simulator device sees.
    struct Config: Codable, Equatable {
        var generation: Int
        var environment: [String: String]

        /// The configuration in `environment`: its `HERDR_*` entries. The one place that
        /// decides what counts; the digest, the test's send and the app's apply all use it.
        init(generation: Int, environment: [String: String]) {
            self.generation = generation
            self.environment = Self.entries(of: environment)
        }

        static func entries(of environment: [String: String]) -> [String: String] {
            environment.filter { isEntry($0.key) }
        }

        static func isEntry(_ key: String) -> Bool {
            key.hasPrefix("HERDR_")
        }
    }

    /// The keys the app reads once per process (a `static let`, a launch-time read): a reset
    /// cannot change what they did, so an app is reused for another configuration only when
    /// every one of these has the same value (`XCUIApplication.reused(acrossConfigurations:)`).
    /// Tools/ci/uitest_config_lint.py keeps this exactly the keys of its cached sites plus
    /// the launch-time reads it lists by hand.
    static let launchOnlyKeys: Set<String> = [
        "HERDR_CLAIM_GRACE_MS", "HERDR_COLUMN_WIDTH_READOUT_HOLD", "HERDR_CRASH_REPORT_URL",
        "HERDR_DESKTOPREF_AGENT_LIST", "HERDR_DESKTOPREF_CAPTURE", "HERDR_DESKTOPREF_SERVED",
        "HERDR_DESKTOPREF_STATE", "HERDR_ECHO_DELAY_MS", "HERDR_LAYOUT_TRANSITIONS",
        "HERDR_MOCK_ACCOUNT_APPROVAL", "HERDR_MOCK_ACCOUNT_ENROL", "HERDR_MOCK_ACCOUNT_FEATURES",
        "HERDR_MOCK_ACCOUNT_MANUAL_REVOKE", "HERDR_MOCK_ACCOUNT_PAIR",
        "HERDR_MOCK_ACCOUNT_PROFILE_ONLY", "HERDR_MOCK_ACCOUNT_SHARES",
        "HERDR_MOCK_ACCOUNT_SIGNED_IN", "HERDR_MOCK_ACCOUNT_STORED_HINT",
        "HERDR_MOCK_ACCOUNT_SYNC_OFFLINE", "HERDR_MOCK_AVATARS", "HERDR_MOCK_GRAM_BOTTOM_ARRIVAL",
        "HERDR_MOCK_GRAM_LIST_FAIL", "HERDR_MOCK_GRAM_MARK_READ_FAIL", "HERDR_MOCK_GRAM_POST_FAIL",
        "HERDR_MOCK_GRAM_SAVED", "HERDR_MOCK_GRAM_WARM_ARRIVAL",
        "HERDR_MOCK_HISTORY_KEYFRAME_ROWS", "HERDR_MOCK_KEEP_OPEN_FOLDERS", "HERDR_MOCK_LIST_FAIL",
        "HERDR_MOCK_NOW", "HERDR_MOCK_PAIR_CANCEL", "HERDR_MOCK_PAIR_OUTCOME",
        "HERDR_MOCK_PAIR_UNLISTED", "HERDR_MOCK_PUSH_TAP",
        "HERDR_MOCK_ROSTER_FOLDERS", "HERDR_MOCK_TOPICS", "HERDR_MOCK_TOPICS_ACCEPT_REVERTS",
        "HERDR_MOCK_TOPICS_FAIL_CODE", "HERDR_MOCK_TOPICS_FAIL_FIRST", "HERDR_MOCK_TOPICS_GONE_AT",
        "HERDR_MOCK_TOPICS_LONG", "HERDR_MOCK_TOPICS_NO_TRANSCRIPT_TOPIC",
        "HERDR_MOCK_TOPICS_RELAY", "HERDR_MOCK_TOPICS_SEED_TOO_LARGE",
        "HERDR_MOCK_TOPICS_SEND_DELAY", "HERDR_MOCK_TOPICS_SEND_REFUSE",
        "HERDR_MOCK_TOPICS_SESSIONS", "HERDR_MOCK_TOPICS_STALE_AFTER_SETTLE",
        "HERDR_MOCK_TOPICS_START_FAILS", "HERDR_MOCK_TOPICS_SUGGEST",
        "HERDR_MOCK_TOPICS_SUGGEST_AFTER", "HERDR_MOCK_TOPICS_SUGGEST_LIST_ONLY",
        "HERDR_MOCK_TOPICS_SWITCH", "HERDR_MOCK_TOPICS_SWITCH_APPLY_AFTER",
        "HERDR_MOCK_TOPICS_SWITCH_APPLY_SILENT", "HERDR_MOCK_TOPICS_SWITCH_BUSY",
        "HERDR_MOCK_TOPICS_SWITCH_IDLE", "HERDR_MOCK_TOPICS_SWITCH_NO_WHEN_IDLE",
        "HERDR_MOCK_TOPICS_SWITCH_PENDING", "HERDR_MOCK_TOPICS_TRANSCRIPT_STARTUP",
        "HERDR_MOCK_TOPICS_UNREACHABLE", "HERDR_MOCK_VOICE_HOLD", "HERDR_MOCK_VOICE_MANUAL",
        "HERDR_MOCK_VOICE_TRANSCRIPT", "HERDR_MOCK_WAITING_MANUAL", "HERDR_NO_ANIMATIONS",
        "HERDR_SCREENSHOT_MOCK", "HERDR_SNAPSHOT_STRESS", "HERDR_SNAPSHOT_STRESS_DWELL",
        "HERDR_SNAPSHOT_STRESS_EVERY", "HERDR_STEADY_CARET", "HERDR_UITEST_REUSE",
        "HERDR_USAGE_PING_URL"
    ]

    /// The entries of `environment` a reset cannot change (`launchOnlyKeys`).
    static func launchOnly(_ environment: [String: String]) -> [String: String] {
        environment.filter { launchOnlyKeys.contains($0.key) }
    }

    /// The file `Config` for the app launched with `token` travels in, under `directory`
    /// (each side's `SIMULATOR_SHARED_RESOURCES_DIRECTORY`).
    static func configFile(token: String, in directory: String) -> URL {
        URL(fileURLWithPath: directory).appendingPathComponent("herdr-uitest/\(token).json")
    }

    /// SHA-256 of the `HERDR_*` entries of `environment` as sorted `key=value` lines. The
    /// probe shows the applied configuration's, and the test compares it with the one it
    /// launched or sent: a configuration that did not arrive whole fails the test.
    static func configDigest(_ environment: [String: String]) -> String {
        let entries = Config.entries(of: environment)
        let lines = entries.keys.sorted().map { "\($0)=\(entries[$0] ?? "")" }.joined(separator: "\n")
        return SHA256.hash(data: Data(lines.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The probe's label: `<token>:<generation>@<digest>`, then `:dirty <why>` when the last
    /// reset failed closed. One spelling for both sides.
    static func probeLabel(token: String, generation: Int, digest: String, failure: String? = nil) -> String {
        let label = "\(token):\(generation)@\(digest)"
        return failure.map { dirtyPrefix(of: label) + " \($0)" } ?? label
    }

    /// What every failed-closed label after a probe reading `label` starts with.
    static func dirtyPrefix(of label: String) -> String {
        "\(label):dirty"
    }
}
#endif
