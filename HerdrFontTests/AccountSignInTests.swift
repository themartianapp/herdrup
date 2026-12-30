import HerdrKit
import SwiftUI
import UIKit
import XCTest
@testable import Herdr

/// Account sign-in: what the Claude sign-in sheet says and does when a sign-in can't start or is
/// slow, that it leaves no login pane open on the box, and what HerdrUp's own sign-in does with an
/// earlier account's leftover sync file.
@MainActor
final class AccountSignInTests: XCTestCase {
    private let box = LoginBox()
    private var window: UIWindow?
    private var finished = false

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        try await super.tearDown()
    }

    func testASignInThatCannotStartSaysWhy() async throws {
        box.update { $0.offline = true }
        try await showSheet()

        let reason = "Couldn't start sign-in — check the connection to your box and try again."
        let shown = await waitFor(reason)
        XCTAssertTrue(shown, "on screen: \(labels())")
        XCTAssertFalse(labels().contains { $0.contains("may have worked") || $0.contains("45s") },
                       "nothing was sent, so nothing can have worked: \(labels())")
    }

    /// Runs the sheet's real 45 second wait.
    func testASignInSlowerThan45SecondsStillLands() async throws {
        try await showSheet()
        let ready = await waitFor("Paste the code you get back") { self.field() != nil }
        XCTAssertTrue(ready, "on screen: \(labels())")
        try XCTUnwrap(field()).insertText("code-1")
        try await press("Sign in")

        let overdue = await waitFor("Couldn't confirm the sign-in", timeout: 60)
        XCTAssertTrue(overdue, "on screen: \(labels())")
        XCTAssertEqual(box.update { $0.closed }, 0, "the login must keep running")

        box.update { $0.email = "someone@example.com" }
        let landed = await waitFor("Signed in to work", timeout: 12)
        XCTAssertTrue(landed, "on screen: \(labels())")
        for _ in 0..<50 where !finished { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(finished, "the sheet hands back to Accounts")
        XCTAssertEqual(box.update { $0.closed }, 1, "a finished sign-in leaves no pane behind")
    }

    /// Runs the sheet's real 45 second wait.
    func testRetryIsUnavailableWhileReplacingTheLoginPane() async throws {
        try await showSheet()
        let ready = await waitFor("Paste the code you get back") { self.field() != nil }
        XCTAssertTrue(ready, "on screen: \(labels())")
        try XCTUnwrap(field()).insertText("code-1")
        try await press("Sign in")
        let overdue = await waitFor("Couldn't confirm the sign-in", timeout: 60)
        XCTAssertTrue(overdue, "on screen: \(labels())")

        box.update { $0.holdCloses = true }
        try await press("Try again")
        let closing = await waitForBox { $0.closed == 1 && $0.opened >= 2 }
        XCTAssertTrue(closing, "the retry closes the pane it replaces")
        XCTAssertNil(enabledButton("Try again"), "another retry must be unavailable during replacement")
        box.update { $0.holdCloses = false }
        let retried = await waitFor("Paste the code you get back") { self.field() != nil }
        XCTAssertTrue(retried, "on screen: \(labels())")
        XCTAssertEqual(box.update { $0.opened }, 2, "only one replacement should open")

        try await press("Close")
        let clean = await waitForBox { $0.panes.isEmpty }
        XCTAssertTrue(clean, "still open on the box: \(box.update { $0.panes })")
    }

    func testChangingTheMethodWhileAPaneOpensLeavesNoLoginPaneOpen() async throws {
        box.update { $0.holdOpens = true }
        try await showSheet()
        let first = await waitForBox { $0.panes.count == 1 }
        XCTAssertTrue(first)
        try await press("Use a setup token instead")
        let second = await waitForBox { $0.panes.count == 2 }
        XCTAssertTrue(second)
        box.update { $0.holdOpens = false }
        let ready = await waitFor("Paste the code you get back") { self.field() != nil }
        XCTAssertTrue(ready, "on screen: \(labels())")

        try await press("Close")
        let clean = await waitForBox { $0.panes.isEmpty }
        XCTAssertTrue(clean, "still open on the box: \(box.update { $0.panes })")
    }

    func testClosingTheSheetWhileItsPaneOpensLeavesNoLoginPaneOpen() async throws {
        box.update { $0.holdOpens = true }
        try await showSheet()
        let opening = await waitForBox { $0.panes.count == 1 }
        XCTAssertTrue(opening)
        // A swipe down: the sheet goes without its Close button.
        window?.rootViewController = UIViewController()
        try await Task.sleep(for: .seconds(1))
        box.update { $0.holdOpens = false }
        let clean = await waitForBox { $0.panes.isEmpty }
        XCTAssertTrue(clean, "still open on the box: \(box.update { $0.panes })")
    }

    func testSignInIsUnavailableWhilePreparingTheCode() async throws {
        try await showSheet()
        let ready = await waitFor("Paste the code you get back") { self.field() != nil }
        XCTAssertTrue(ready, "on screen: \(labels())")
        try XCTUnwrap(field()).insertText("code-1")
        box.update { $0.holdReads = true }
        defer { box.update { $0.holdReads = false } }
        try await press("Sign in")
        let busy = await waitFor("Signing you in…")
        XCTAssertTrue(busy, "the baseline read must already show progress")
        XCTAssertNil(enabledButton("Sign in"), "another submission must be unavailable during preparation")
        box.update { $0.holdReads = false }
        let sent = await waitForBox { $0.entered.count == 2 }
        XCTAssertTrue(sent)
        XCTAssertEqual(box.update { $0.typed.filter { $0 == "code-1" }.count }, 1)
    }

    func testSwitchWhileStartingDoesNotRunTheOldCommand() async throws {
        try await switchDuringWrite(submit: false)
    }

    func testSwitchWhileSubmittingDoesNotSendTheOldCode() async throws {
        try await switchDuringWrite(submit: true)
    }

    private func switchDuringWrite(submit: Bool) async throws {
        defer { box.update { $0.holdWrite = false; $0.delayRemoval = false } }
        box.update { $0.holdWrite = !submit }
        try await showSheet()
        if submit {
            let ready = await waitFor("Paste the code you get back") { self.field() != nil }
            XCTAssertTrue(ready)
            try XCTUnwrap(field()).insertText("code-1")
            box.update { $0.holdWrite = true }
            try await press("Sign in")
        }
        let suspended = await waitForBox { $0.writeWaiting }
        XCTAssertTrue(suspended)
        box.update { $0.delayRemoval = true }
        try await press("Use a setup token instead")
        let replaced = await waitForBox { $0.entered.last == "w1:p2" && $0.panes.count == 2 && $0.closed == 1 }
        XCTAssertTrue(replaced)
        let ready = await waitFor("Paste the code you get back") { self.field() != nil }
        XCTAssertTrue(ready)
        box.update { $0.holdWrite = false }
        let answered = await waitForBox { !$0.writeWaiting }
        XCTAssertTrue(answered)
        // Drive the replacement through the same RPCs before checking the old pane.
        try XCTUnwrap(field()).insertText("code-2")
        try await press("Sign in")
        let completed = await waitForBox { $0.entered.filter { $0 == "w1:p2" }.count == 2 }
        XCTAssertTrue(completed)
        XCTAssertEqual(box.update { $0.entered.filter { $0 == "w1:p1" }.count }, submit ? 1 : 0)
    }

    /// The launch couldn't delete the last account's file, so it syncs in memory. The next
    /// sign-in must still wait for the file: a later launch would push its queue into the new
    /// account.
    func testALeftoverSyncFileBlocksTheNextSignInUntilItIsGone() async throws {
        let file = StuckSyncFile()
        let suite = "account-sign-in-tests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let provider = ClosedProvider()
        let account = HerdrUpAccount(client: MockAccountService.shared.client, tokens: InMemoryAccountTokenStore(),
                                     hints: InMemoryAccountHintStore(hint: nil), syncStore: file,
                                     providers: provider, defaults: defaults)

        await account.signIn(.apple)
        XCTAssertEqual(provider.asked, 0, "sign-in went on over the last account's file")
        XCTAssertEqual(account.notice?.message.contains("couldn't delete its synced copy"), true)

        file.stuck = false
        await account.signIn(.apple)
        XCTAssertGreaterThan(provider.asked, 0, "sign-in stays refused although the file can go")
        XCTAssertNil(try file.loadSyncState(), "the last account's queue is still on disk")
    }

    // MARK: - The sheet on screen

    private func showSheet() async throws {
        let account = try JSONDecoder().decode(CredentialAccount.self, from: Data(LoginBox.account(email: nil).utf8))
        let window = UIWindow(windowScene: try await HostApp.scene())
        window.rootViewController = UIHostingController(rootView: AccountLoginSheet(
            client: HerdrClient(transport: box), account: account, onFinished: { [weak self] in self?.finished = true }))
        window.makeKeyAndVisible()
        self.window = window
        // SwiftUI makes its accessibility elements only while the engine is on.
        _ = UIApplication.shared.accessibilityActivate()
    }

    private func waitFor(_ label: String, timeout: TimeInterval = 15, also: () -> Bool = { true }) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if labels().contains(label), also() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    private func waitForBox(_ condition: (LoginBox.State) -> Bool) async -> Bool {
        for _ in 0..<50 {
            if box.update({ condition($0) }) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// The enabled button whose label starts with `label`: one with a second line reads both.
    private func enabledButton(_ label: String) -> NSObject? {
        elements().first {
            $0.accessibilityLabel?.hasPrefix(label) == true && $0.accessibilityTraits.contains(.button)
                && !$0.accessibilityTraits.contains(.notEnabled)
        }
    }

    private func press(_ label: String) async throws {
        // The button is enabled one update after the code is in.
        for _ in 0..<25 {
            if let button = enabledButton(label) {
                XCTAssertTrue(button.accessibilityActivate(), "\(label) did nothing")
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTFail("no \(label) button; on screen: \(labels())")
    }

    private func labels() -> [String] { elements().compactMap(\.accessibilityLabel) }

    private func field() -> (UIView & UITextInput)? {
        elements().lazy.compactMap { $0 as? (UIView & UITextInput) }.first
    }

    /// Every view and accessibility element in the window.
    private func elements() -> [NSObject] {
        var seen = Set<ObjectIdentifier>()
        var all: [NSObject] = []
        func walk(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            all.append(object)
            if let listed = object.accessibilityElements as? [NSObject] {
                listed.forEach(walk)
            } else {
                // Elements without children report `NSNotFound`.
                let count = object.accessibilityElementCount()
                if count != NSNotFound {
                    for index in 0..<count {
                        if let child = object.accessibilityElement(at: index) as? NSObject { walk(child) }
                    }
                }
            }
            (object as? UIView)?.subviews.forEach(walk)
        }
        if let window { walk(window) }
        return all
    }
}

/// A box with one Claude account and its login panes.
private final class LoginBox: HerdrTransport, @unchecked Sendable {
    struct State {
        var offline = false
        var email: String?
        var closed = 0
        var opened = 0
        /// The panes open now.
        var panes: Set<String> = []
        /// What was typed into them.
        var typed: [String] = []
        /// The box does what it is asked but its answer is still on the way.
        var holdOpens = false
        var holdCloses = false
        var holdReads = false
        var holdWrite = false
        var writeWaiting = false
        var delayRemoval = false
        var entered: [String] = []
    }

    private let lock = NSLock()
    private var state = State()

    @discardableResult
    func update<T>(_ body: (inout State) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(&state)
    }

    static func account(email: String?) -> String {
        let field = email.map { #","email":"\#($0)""# } ?? ""
        return #"{"id":"a1","kind":"claude","label":"work","active":false,"config_dir":"/home/box/.claude-work"\#(field)}"#
    }

    func roundTrip(_ requestLine: String) async throws -> String {
        let now = update { $0 }
        if now.offline { throw URLError(.notConnectedToInternet) }
        let request = try JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any]
        let id = request?["id"] as? String ?? ""
        let params = request?["params"] as? [String: Any]
        let result: String
        switch request?["method"] as? String {
        case "pane.split":
            let pane = update { state in
                state.opened += 1
                let pane = "w1:p\(state.opened)"
                state.panes.insert(pane)
                return pane
            }
            while update({ $0.holdOpens }) { try await Task.sleep(for: .milliseconds(20)) }
            result = #"{"type":"pane_info","pane":{"pane_id":"\#(pane)"}}"#
        case "pane.send_text":
            update { $0.typed.append(params?["text"] as? String ?? "") }
            if params?["pane_id"] as? String == "w1:p1", now.holdWrite {
                update { $0.writeWaiting = true }
                while update({ $0.holdWrite }) { try await Task.sleep(for: .milliseconds(20)) }
                update { $0.writeWaiting = false }
            }
            result = #"{"type":"ok"}"#
        case "pane.send_keys":
            update { $0.entered.append(params?["pane_id"] as? String ?? "") }
            result = #"{"type":"ok"}"#
        case "agent.read":
            while update({ $0.holdReads }) { try await Task.sleep(for: .milliseconds(20)) }
            result = #"{"type":"pane_read","read":{"pane_id":"w1:p9","text":"Open https://example.com/oauth to sign in"}}"#
        case "accounts.list": result = #"{"type":"accounts_list","accounts":[\#(Self.account(email: now.email))]}"#
        case "pane.close":
            update { $0.closed += 1 }
            while update({ $0.delayRemoval }) { try await Task.sleep(for: .milliseconds(20)) }
            update { $0.panes.remove(params?["pane_id"] as? String ?? "") }
            while update({ $0.holdCloses }) { try await Task.sleep(for: .milliseconds(20)) }
            result = #"{"type":"ok"}"#
        default: result = #"{"type":"ok"}"#
        }
        return #"{"id":"\#(id)","result":\#(result)}"#
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

/// The last account's sync state, on a disk that refuses to delete it while `stuck`.
private final class StuckSyncFile: SyncStateStore, @unchecked Sendable {
    var stuck = true
    private let file = InMemorySyncStateStore(state: SyncState(since: 5))

    func loadSyncState() throws -> SyncState? { try file.loadSyncState() }
    func saveSyncState(_ state: SyncState) throws { try file.saveSyncState(state) }
    func loadRefusedSends() -> [UUID] { file.loadRefusedSends() }
    func saveRefusedSends(_ ids: [UUID]) { file.saveRefusedSends(ids) }
    func deleteSyncState() throws {
        if stuck { throw CocoaError(.fileWriteNoPermission) }
        try file.deleteSyncState()
    }
}

/// A provider sheet the person closes at once.
@MainActor
private final class ClosedProvider: AccountProviderSignIn {
    private(set) var asked = 0

    func signIn(_ provider: AccountProvider, nonce: String) async throws -> ProviderCredential {
        asked += 1
        throw ProviderSignInError.cancelled
    }
}
