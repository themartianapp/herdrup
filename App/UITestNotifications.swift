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
