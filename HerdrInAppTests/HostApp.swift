import UIKit
@testable import Herdr

/// The app a hosted test bundle runs in. Compiled into HerdrInAppTests and HerdrFontTests.
///
/// When the simulator's home screen (SpringBoard) crashes just after the launch, the host is left
/// in the background, where it never gets a window scene.
@MainActor
enum HostApp {
    /// While there is no scene in front, ask for it this often, and give up after `limit`. More
    /// than once: SpringBoard needs some seconds to come back, and may drop a request before that.
    static let askEvery: TimeInterval = 3
    static let limit: TimeInterval = 30

    /// The scene in front, asking for the app to come to the front while there is none.
    static func scene() async throws -> UIWindowScene {
        let start = Date()
        var nextAsk = askEvery
        while true {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            if let scene = scenes.first(where: { $0.activationState == .foregroundActive }) { return scene }
            let waited = Date().timeIntervalSince(start)
            if waited >= limit { throw NoScene(state: UITestConfig.hostState()) }
            if waited >= nextAsk {
                nextAsk += askEvery
                bringToFront()
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Asks the simulator to open the app it is already running. Private API, in the test bundles only.
    static func bringToFront() {
        let shared = NSSelectorFromString("defaultWorkspace")
        let open = NSSelectorFromString("openApplicationWithBundleID:")
        guard let type = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type, type.responds(to: shared),
              let workspace = type.perform(shared)?.takeUnretainedValue() as? NSObject, workspace.responds(to: open)
        else { return NSLog("HostApp: cannot ask to come to the front") }
        typealias Open = @convention(c) (NSObject, Selector, NSString) -> Bool
        let call = unsafeBitCast(workspace.method(for: open), to: Open.self)
        let accepted = call(workspace, open, (Bundle.main.bundleIdentifier ?? "") as NSString)
        NSLog("HostApp: asked to come to the front, accepted %d", accepted ? 1 : 0)
    }

    private struct NoScene: LocalizedError {
        let state: String
        var errorDescription: String? { "the app never came to the front: \(state)" }
    }
}
