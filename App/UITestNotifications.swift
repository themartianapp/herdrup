#if DEBUG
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
}
#endif
