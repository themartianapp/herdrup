import UIKit
import HerdrKit

/// The app side of the anonymous daily usage ping (`UsagePing`) and the brand-new-install
/// first-steps count (`FirstSteps`), both in HerdrKit: RootView calls `foregrounded()` each
/// time its scene becomes active, and the rest of the app reports first-steps milestones
/// through `firstStep(_:isDemo:)`.
///
/// Release builds send to the guest relay. DEBUG builds never send to it: every UI test,
/// screenshot / mock mode and reference capture runs a DEBUG build, and so does a developer's
/// own phone, which is not an install to count. A DEBUG launch sends only when
/// `HERDR_USAGE_PING_URL` (for `/v1/ping`) or `HERDR_FIRST_STEP_URL` (for `/v1/first-step`)
/// names a stub endpoint to send to instead.
@MainActor
enum UsagePingLaunch {
    private static let pinger: UsagePing? = {
        #if DEBUG
        guard let stub = UITestConfig.environment["HERDR_USAGE_PING_URL"],
              let endpoint = URL(string: stub)
        else { return nil }
        return UsagePing(endpoint: endpoint)
        #else
        return UsagePing()
        #endif
    }()

    #if DEBUG
    private static var firstSteps: FirstSteps? {
        UITestConfig.cached {
            guard let stub = UITestConfig.environment["HERDR_FIRST_STEP_URL"],
                  let endpoint = URL(string: stub)
            else { return nil }
            return FirstSteps(endpoint: endpoint)
        }
    }
    #else
    private static let firstSteps: FirstSteps? = FirstSteps()
    #endif

    private static func clientMetadata() -> (platform: UsagePing.Platform, version: String, build: String) {
        let process = ProcessInfo.processInfo
        let platform = UsagePing.Platform(isiOSAppOnMac: process.isiOSAppOnMac,
                                          isMacCatalystApp: process.isMacCatalystApp,
                                          isPad: UIDevice.current.userInterfaceIdiom == .pad)
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return (platform, version, build)
    }

    private static func hasPriorInstallData() -> Bool {
        if !SavedHostsStore.shared.hosts.isEmpty { return true }
        let shared = ShareStorage.defaults
        for key in [ShareStorage.hostsKey, ShareStorage.guestsKey, ShareStorage.sessionsKey] {
            if shared.object(forKey: key) != nil { return true }
        }
        let standard = UserDefaults.standard
        for key in [
            GitHubStarPrompt.sentPromptsKey,
            GitHubStarPrompt.answeredKey,
            ChatTextSize.storageKey,
            ChatPreference.key,
            PredictiveEchoSetting.key,
        ] {
            if standard.object(forKey: key) != nil { return true }
        }
        return false
    }

    static func foregrounded() {
        guard pinger != nil || firstSteps != nil else { return }
        // Decide new-install eligibility synchronously BEFORE UsagePing can create
        // `usagePing.install` on a fresh launch.
        if firstSteps != nil {
            FirstSteps.decideEligibility(hasPriorData: hasPriorInstallData(), in: .standard)
        }
        let meta = clientMetadata()
        if let pinger {
            Task { await pinger.pingIfDue(platform: meta.platform, version: meta.version, build: meta.build) }
        }
        if let firstSteps {
            Task { await firstSteps.foregrounded(platform: meta.platform, version: meta.version, build: meta.build) }
        }
    }

    static func firstStep(_ step: FirstSteps.Step, isDemo: Bool = false) {
        guard !isDemo, let firstSteps else { return }
        let meta = clientMetadata()
        Task {
            await firstSteps.record(step, isDemo: isDemo, platform: meta.platform,
                                    version: meta.version, build: meta.build)
        }
    }
}
