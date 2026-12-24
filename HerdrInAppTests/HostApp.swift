import UIKit
@testable import Herdr

/// The app a hosted test bundle runs in. Compiled into HerdrInAppTests and HerdrFontTests.
///
/// Xcode sometimes starts the host in the background, where it never gets a window scene.
@MainActor
enum HostApp {
    /// The scene in front. Asks once for the app to come to the front if there is none after 3 s.
    static func scene() async throws -> UIWindowScene {
        let start = Date()
        var asked = false
        while true {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            if let scene = scenes.first(where: { $0.activationState == .foregroundActive }) { return scene }
            let waited = Date().timeIntervalSince(start)
            if waited >= 3, !asked {
                asked = true
                bringToFront()
            }
            if waited >= 13 { throw NoScene(state: UITestConfig.hostState()) }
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
        var errorDescription: String? { "the app has no scene in front, 10 s after asking to come to the front: \(state)" }
    }
}
