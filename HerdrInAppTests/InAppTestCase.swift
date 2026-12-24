import Hammer
import UIKit
import XCTest
@testable import Herdr

/// Base class for in-process UI tests (`HerdrInAppTests`) powered by `lyft/Hammer`.
///
/// Each test calls `launch(mock:environment:)`, which drives the app's existing
/// `UITestReset.shared.resetInProcess(environment:)` path (`UITestConfig.apply` +
/// holder resets + `launchResets` + fresh `RootView` identity) instead of relaunching
/// the process, then attaches a Hammer `EventGenerator` to the app's key window.
@MainActor
class InAppTestCase: XCTestCase {
    var hammer: EventGenerator!
    private var animationsWereEnabled = true
    private let watchdog = Watchdog()

    var hasSidebar: Bool { UIDevice.current.userInterfaceIdiom != .phone }

    override func setUp() async throws {
        UITestConfig.inAppTestBegan = true
        watchdog.start(test: name, limit: 90)
        try await super.setUp()
        // Leave `continueAfterFailure` on. Stopping at a failure makes XCTest run the async
        // tearDown while the test still holds the main actor, and both then wait forever.
        animationsWereEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
    }

    override func tearDown() async throws {
        watchdog.step("tearDown")
        if let hammer {
            try? await hammer.finish()
            self.hammer = nil
        }
        UIView.setAnimationsEnabled(animationsWereEnabled)
        try await super.tearDown()
        watchdog.stop()
    }

    /// Resets the running app into `mock` with `environment` via `UITestReset` and
    /// attaches a fresh `EventGenerator` to the key window.
    func launch(mock: String, environment: [String: String] = [:]) async throws {
        if let existing = hammer {
            try? await existing.finish()
            hammer = nil
        }
        guard UITestConfig.hostsInAppTests else { throw HarnessError.plainApp }
        var env = environment
        env["HERDR_SCREENSHOT_MOCK"] = mock
        watchdog.step("reset to \(mock)")
        if let problem = await UITestReset.shared.resetInProcess(environment: env) {
            throw HarnessError.reset(problem)
        }
        watchdog.step("find the window")
        let window = try await activeWindow()
        var settings = EventGenerator.settings
        settings.waitTimeout = 10
        settings.windowReadyTimeout = 10
        watchdog.step("wait for the window to be ready")
        let generator = try await EventGenerator(window: window, settings: settings)
        generator.showTouches = false
        hammer = generator
        watchdog.step("wait for the first frame")
        try await generator.waitUntilFrameIsRendered()
        watchdog.step("launched \(mock)")
    }

    private func activeWindow() async throws -> UIWindow {
        let start = Date()
        var states = ["at once: \(UITestConfig.hostState())"]
        var asked = false
        while true {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let activeScenes = scenes.filter { $0.activationState == .foregroundActive }
            let candidates = (activeScenes.isEmpty ? scenes : activeScenes).flatMap(\.windows)
            if let key = candidates.first(where: { $0.isKeyWindow && !$0.isHidden })
                ?? candidates.first(where: { !$0.isHidden && $0.rootViewController != nil })
            {
                NSLog("InAppTest: window after %.1f s (asked %d); %@", Date().timeIntervalSince(start), asked ? 1 : 0, UITestConfig.hostState())
                return key
            }
            let waited = Date().timeIntervalSince(start)
            if waited >= 3, !asked {
                // Xcode sometimes starts the host in the background, where it never gets a scene.
                asked = true
                states.append("after 3 s: \(UITestConfig.hostState())")
                bringToFront()
            }
            if waited >= 13 {
                states.append("10 s after asking to come to the front: \(UITestConfig.hostState())")
                NSLog("InAppTest: %@", states.joined(separator: " | "))
                // No later test in this process would get one either. Xcode starts the host again.
                fatalError("the app was started in the background and has no window")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Asks the simulator to open the app it is already running. Private API, in the test bundle only.
    private func bringToFront() {
        let shared = NSSelectorFromString("defaultWorkspace")
        let open = NSSelectorFromString("openApplicationWithBundleID:")
        guard let type = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type, type.responds(to: shared),
              let workspace = type.perform(shared)?.takeUnretainedValue() as? NSObject, workspace.responds(to: open)
        else { return NSLog("InAppTest: cannot ask to come to the front") }
        typealias Open = @convention(c) (NSObject, Selector, NSString) -> Bool
        let call = unsafeBitCast(workspace.method(for: open), to: Open.self)
        let accepted = call(workspace, open, (Bundle.main.bundleIdentifier ?? "") as NSString)
        NSLog("InAppTest: asked to come to the front, accepted %d", accepted ? 1 : 0)
    }

    private enum HarnessError: Error {
        /// The app did not start with the resettable root (`UITestConfig.hostsInAppTests`).
        case plainApp
        case reset(String)
    }

    // MARK: - Checks on awaited values (XCTest's own take autoclosures, which cannot await)

    func require<T>(_ value: T?, _ message: String = "", file: StaticString = #filePath,
                    line: UInt = #line) throws -> T {
        if value == nil { NSLog("InAppTest: %@: %@", message, onScreen()) }
        return try XCTUnwrap(value, message, file: file, line: line)
    }

    func assertFound(_ node: ElementSnapshot?, _ message: String = "", file: StaticString = #filePath,
                     line: UInt = #line) {
        if node == nil { NSLog("InAppTest: %@: %@", message, onScreen()) }
        XCTAssertTrue(node != nil, message, file: file, line: line)
    }

    func assertMissing(_ node: ElementSnapshot?, _ message: String = "", file: StaticString = #filePath,
                       line: UInt = #line) {
        XCTAssertTrue(node == nil, message, file: file, line: line)
    }

    func assertHolds(_ condition: Bool, _ message: String = "", file: StaticString = #filePath,
                     line: UInt = #line) {
        XCTAssertTrue(condition, message, file: file, line: line)
    }

    func assertFails(_ condition: Bool, _ message: String = "", file: StaticString = #filePath,
                     line: UInt = #line) {
        XCTAssertFalse(condition, message, file: file, line: line)
    }

    /// The titles in the window's tab bar, in order; nil without a tab bar.
    func tabBarTitles() -> [String?]? {
        func find(_ view: UIView) -> UITabBar? {
            if let bar = view as? UITabBar { return bar }
            for child in view.subviews { if let bar = find(child) { return bar } }
            return nil
        }
        return find(hammer.window)?.items?.map(\.title)
    }

    // MARK: - Snapshot & element helpers

    /// Flattened accessibility snapshot of the app's window, back to front.
    func allNodes() -> [ElementSnapshot] {
        var result: [ElementSnapshot] = []
        func walk(_ node: ElementSnapshot) {
            result.append(node)
            for child in node.children { walk(child) }
        }
        walk(hammer.elementSnapshot())
        return result
    }

    func nodes(matching predicate: (ElementSnapshot) -> Bool) -> [ElementSnapshot] {
        allNodes().filter(predicate)
    }

    /// Best matching node: prefers visible+hittable, then visible, then any match.
    func node(matching predicate: (ElementSnapshot) -> Bool) -> ElementSnapshot? {
        let matches = nodes(matching: predicate)
        return matches.first(where: { $0.isVisible && $0.isHittable })
            ?? matches.first(where: \.isVisible)
            ?? matches.first
    }

    /// An agent's row is one element that reads "Initial J, needs you, jarvis, …". XCUITest also
    /// lists the texts inside it; in the app only the row itself is there, so each part counts.
    private static func isLabelled(_ node: ElementSnapshot, _ label: String) -> Bool {
        if node.label == label { return true }
        guard node.identifier?.hasPrefix("agent-row-") == true, let text = node.label else { return false }
        return text.components(separatedBy: ", ").contains(label)
    }

    /// What is on screen, for a failure message.
    private func onScreen() -> String {
        let texts = allNodes().filter(\.isVisible).compactMap { node -> String? in
            guard node.label != nil || node.identifier != nil else { return nil }
            return "\(node.identifier ?? "-"): \((node.label ?? "").prefix(60))"
        }
        return "on screen: " + texts.joined(separator: " | ").prefix(3000)
    }

    func node(id: String) -> ElementSnapshot? {
        node { $0.identifier == id }
    }

    func node(label: String, traits: UIAccessibilityTraits = []) -> ElementSnapshot? {
        node { Self.isLabelled($0, label) && $0.traits.contains(traits) }
    }

    func button(id: String) -> ElementSnapshot? {
        node { $0.identifier == id && $0.traits.contains(.button) } ?? node(id: id)
    }

    func button(label: String) -> ElementSnapshot? {
        node { $0.label == label && $0.traits.contains(.button) }
    }

    /// Waits until a node matching `predicate` appears, returning it (or nil on timeout).
    func waitForNode(timeout: TimeInterval = 10,
                     matching predicate: @escaping (ElementSnapshot) -> Bool) async -> ElementSnapshot? {
        do {
            return try await hammer.waitUntilExists(self.node(matching: predicate), timeout: timeout)
        } catch {
            return nil
        }
    }

    func waitForID(_ id: String, timeout: TimeInterval = 10) async -> ElementSnapshot? {
        await waitForNode(timeout: timeout) { $0.identifier == id }
    }

    func waitForLabel(_ label: String, traits: UIAccessibilityTraits = [],
                      timeout: TimeInterval = 10) async -> ElementSnapshot? {
        await waitForNode(timeout: timeout) { Self.isLabelled($0, label) && $0.traits.contains(traits) }
    }

    /// Waits until `condition()` returns true; returns false on timeout instead of throwing.
    func waitUntilTrue(timeout: TimeInterval = 10,
                       _ condition: @escaping () -> Bool) async -> Bool {
        do {
            try await hammer.waitUntil(condition(), timeout: timeout)
            return true
        } catch {
            return false
        }
    }

    /// Waits until no node matches `predicate`.
    func waitUntilGone(timeout: TimeInterval = 5,
                       matching predicate: @escaping (ElementSnapshot) -> Bool) async -> Bool {
        await waitUntilTrue(timeout: timeout) { self.node(matching: predicate) == nil }
    }

    func waitUntilGone(id: String, timeout: TimeInterval = 5) async -> Bool {
        await waitUntilGone(timeout: timeout) { $0.identifier == id }
    }

    func waitUntilGone(label: String, timeout: TimeInterval = 5) async -> Bool {
        await waitUntilGone(timeout: timeout) { Self.isLabelled($0, label) }
    }

    /// Taps the element, dragging the content up first while it is below the fold (as XCUITest does).
    func tap(_ snapshot: ElementSnapshot) async throws {
        let name = snapshot.identifier ?? snapshot.label ?? "element"
        var target = snapshot
        for _ in 0..<5 where !target.isVisible {
            watchdog.step("scroll to \(name)")
            let bounds = hammer.window.bounds
            try await hammer.fingerDrag(from: CGPoint(x: bounds.midX, y: bounds.height * 0.8),
                                        to: CGPoint(x: bounds.midX, y: bounds.height * 0.5), duration: 0.3)
            // Wait for this row to stop moving, not for all animations: a status icon may never stop.
            // SwiftUI may have made a new element for the row, so look it up each time.
            for _ in 0..<30 {
                let before = target.frame
                try await Task.sleep(for: .milliseconds(100))
                target = node { $0.identifier == snapshot.identifier && $0.label == snapshot.label } ?? target
                if target.frame == before { break }
            }
        }
        watchdog.step("tap \(name)")
        try await hammer.fingerTap(at: target.element)
    }

    /// Types text into the current first responder with autocorrection/smart-punctuation off
    /// so the typed characters match literally (per Hammer's keyboard guide).
    func type(_ text: String) async throws {
        watchdog.step("type \(text)")
        disableAutocorrectionOnFirstResponder()
        try await hammer.keyType(text)
    }

    private func disableAutocorrectionOnFirstResponder() {
        func walk(_ view: UIView) {
            if view.isFirstResponder {
                if let field = view as? UITextField {
                    field.autocorrectionType = .no
                    field.spellCheckingType = .no
                    field.smartQuotesType = .no
                    field.smartDashesType = .no
                } else if let textView = view as? UITextView {
                    textView.autocorrectionType = .no
                    textView.spellCheckingType = .no
                    textView.smartQuotesType = .no
                    textView.smartDashesType = .no
                }
                return
            }
            for subview in view.subviews { walk(subview) }
        }
        walk(hammer.window)
    }
}
