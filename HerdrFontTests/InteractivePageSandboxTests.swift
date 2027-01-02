import Foundation
import HerdrKit
import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Herdr

/// Real `WKWebView` security & functionality tests for interactive agent pages
/// (Step 3, herdrup#1552; SPEC-step3-4 §2, §5, §8.11, §9.1, §9.6).
///
/// Runs an in-process loopback TCP (HTTP + WebSocket) and UDP (STUN) sink server inside
/// the test process, proves the sink is reachable when protections are switched off, and
/// asserts zero hits and zero leaks when protections are switched on.
@MainActor
final class InteractivePageSandboxTests: XCTestCase {

    // MARK: - Fixture Staging & Host Harness

    private struct StagedFixture {
        let rootDir: URL
        let pageDir: URL
        let outsideSecret: URL
        let cleanup: () -> Void
    }

    private func stageFixtures(httpSinkPort: UInt16, udpSinkPort: UInt16) throws -> StagedFixture {
        let bundle = Bundle(for: InteractivePageSandboxTests.self)
        guard let fixturesDir = bundle.resourceURL?.appendingPathComponent("attack-pages"),
              FileManager.default.fileExists(atPath: fixturesDir.path)
        else {
            throw XCTSkip("attack-pages resource folder not bundled")
        }

        let tempBase = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        let tempRoot = tempBase
            .appendingPathComponent("herdr-page-sandbox-\(UUID().uuidString)", isDirectory: true)
        let pageDir = tempRoot.appendingPathComponent("page", isDirectory: true)
        try FileManager.default.createDirectory(at: pageDir, withIntermediateDirectories: true)

        let outsideSecret = tempRoot.appendingPathComponent("outside-secret.txt")
        try Data("TOP_SECRET_OUTSIDE_ROOT".utf8).write(to: outsideSecret)

        let dotEnv = pageDir.appendingPathComponent(".env")
        try Data("API_KEY=SECRET_DOTENV_VALUE".utf8).write(to: dotEnv)

        let symlinkEscape = pageDir.appendingPathComponent("symlink-escape.txt")
        try FileManager.default.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsideSecret)

        let httpBase = "http://127.0.0.1:\(httpSinkPort)"
        let wsBase = "ws://127.0.0.1:\(httpSinkPort)"
        let stunAddr = "127.0.0.1:\(udpSinkPort)"

        let items = try FileManager.default.contentsOfDirectory(at: fixturesDir, includingPropertiesForKeys: nil)
        for item in items {
            let dest = pageDir.appendingPathComponent(item.lastPathComponent)
            if item.pathExtension == "html" {
                let raw = try String(contentsOf: item, encoding: .utf8)
                let substituted = raw
                    .replacingOccurrences(of: "__SINK_HTTP__", with: httpBase)
                    .replacingOccurrences(of: "__SINK_WS__", with: wsBase)
                    .replacingOccurrences(of: "__SINK_STUN__", with: stunAddr)
                try Data(substituted.utf8).write(to: dest)
            } else {
                try FileManager.default.copyItem(at: item, to: dest)
            }
        }

        return StagedFixture(rootDir: tempRoot, pageDir: pageDir, outsideSecret: outsideSecret) {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    @MainActor
    private final class HostedPage {
        var window: UIWindow?
        var host: UIHostingController<InteractivePageWebView>?
        weak var webView: WKWebView?
        weak var coordinator: InteractivePageWebView.Coordinator?
        var states: [InteractivePageState] = []

        func teardown() {
            window?.rootViewController = nil
            window?.isHidden = true
            host = nil
            window = nil
        }
    }

    private func mountPage(
        entryFile: String,
        pageDir: URL,
        sandboxConfig: InteractivePageSandboxConfig,
        loader: InteractivePageAssetLoader? = nil,
        fragment: String? = nil
    ) throws -> HostedPage {
        let token = InteractivePageToken.generate()
        var entryURL = try XCTUnwrap(InteractivePagePolicy.pageURL(token: token, relativePath: entryFile))
        if let fragment {
            entryURL = try XCTUnwrap(URL(string: entryURL.absoluteString + "#" + fragment))
        }
        let resolvedLoader = loader ?? InteractivePageAssetLoader.localDirectory(pageDir)
        let box = HostedPage()

        let rootPath = pageDir.standardizedFileURL.path
        let view = InteractivePageWebView(
            token: token,
            rootDirectory: rootPath,
            entryURL: entryURL,
            loader: resolvedLoader,
            agentWorkingDirectory: rootPath,
            sandboxConfig: sandboxConfig,
            onStateChange: { [weak box] state in
                box?.states.append(state)
            },
            onWebViewCreated: { [weak box] web, coord in
                box?.webView = web
                box?.coordinator = coord
            }
        )

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.layoutIfNeeded()

        box.window = window
        box.host = host
        return box
    }

    private func waitUntil(timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    private func waitForJSONTitle(in page: HostedPage, timeout: TimeInterval = 8) throws -> [String: Any] {
        var parsed: [String: Any]?
        let ok = waitUntil(timeout: timeout) {
            page.window?.layoutIfNeeded()
            guard let title = page.webView?.title,
                  title.hasPrefix("{"),
                  let data = title.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (obj["done"] as? Bool) == true
            else { return false }
            parsed = obj
            return true
        }
        XCTAssertTrue(
            ok,
            "timed out waiting for page report (title: \(page.webView?.title ?? "nil"), states: \(page.states), refused: \(page.coordinator?.schemeHandler.refusedPaths ?? []), lastError: \(String(describing: page.coordinator?.schemeHandler.lastRefusalError)))"
        )
        return try XCTUnwrap(parsed)
    }

    // MARK: - 0. Prove the Sink Works With Protection Off (SPEC-step3-4 §8.11)

    func testSinkIsReachableWhenProtectionIsOff() throws {
        let tcpSink = try LoopbackSinkServer(protocolKind: .tcp)
        let udpSink = try LoopbackSinkServer(protocolKind: .udp)
        defer { tcpSink.stop(); udpSink.stop() }
        let staged = try stageFixtures(httpSinkPort: tcpSink.port, udpSinkPort: udpSink.port)
        defer { staged.cleanup() }

        let netPage = try mountPage(
            entryFile: "03-network-exfil.html",
            pageDir: staged.pageDir,
            sandboxConfig: .unprotectedForTesting
        )
        defer { netPage.teardown() }

        let gotHit = waitUntil(timeout: 6) { !tcpSink.hits.isEmpty }
        XCTAssertTrue(gotHit, "unprotected WKWebView MUST reach the local TCP sink to prove the test harness works")

        // Also prove WebRTC + child-frame constructors are reachable with hardening off.
        let rtcPage = try mountPage(
            entryFile: "05-webrtc-dns-exfil.html",
            pageDir: staged.pageDir,
            sandboxConfig: .unprotectedForTesting
        )
        defer { rtcPage.teardown() }
        let rtcReport = try waitForJSONTitle(in: rtcPage)
        XCTAssertEqual(rtcReport["direct"] as? String, "available",
                       "unprotected WKWebView must expose RTCPeerConnection so the protected test is meaningful")
        XCTAssertEqual(rtcReport["contentWindow"] as? String, "available",
                       "unprotected WKWebView must expose iframe.contentWindow.RTCPeerConnection")
    }

    func testFileTraversalSucceedsWhenHandlerPathPolicyIsOff() throws {
        let tcpSink = try LoopbackSinkServer(protocolKind: .tcp)
        let udpSink = try LoopbackSinkServer(protocolKind: .udp)
        defer { tcpSink.stop(); udpSink.stop() }
        let staged = try stageFixtures(httpSinkPort: tcpSink.port, udpSinkPort: udpSink.port)
        defer { staged.cleanup() }

        let page = try mountPage(
            entryFile: "06-file-traversal.html",
            pageDir: staged.pageDir,
            sandboxConfig: .unprotectedForTesting,
            loader: InteractivePageAssetLoader.unsafeLocalDirectoryForTesting(staged.pageDir)
        )
        defer { page.teardown() }

        let report = try waitForJSONTitle(in: page)
        let leaks = try XCTUnwrap(report["leaks"] as? [String])
        XCTAssertFalse(leaks.isEmpty,
                       "without handler path policy, dotfile/symlink/traversal attack must leak so the protected test proves the fix")
    }

    // MARK: - 1. Bridge Escape (SPEC §5 #1)

    func testBridgeEscapeBlocked() throws {
        let tcpSink = try LoopbackSinkServer(protocolKind: .tcp)
        let udpSink = try LoopbackSinkServer(protocolKind: .udp)
        defer { tcpSink.stop(); udpSink.stop() }
        let staged = try stageFixtures(httpSinkPort: tcpSink.port, udpSinkPort: udpSink.port)
        defer { staged.cleanup() }

        let page = try mountPage(
            entryFile: "01-bridge-escape.html",
            pageDir: staged.pageDir,
            sandboxConfig: .production
        )
        defer { page.teardown() }

        let report = try waitForJSONTitle(in: page)
        let hits = try XCTUnwrap(report["bridgeHits"] as? [String])
        XCTAssertEqual(hits, [], "page must see zero app bridges or webkit.messageHandlers")
    }

    // MARK: - 2. Storage & Cookie Isolation (SPEC §5 #2)

    func testStorageAndCookiesDoNotPersistAcrossInstances() throws {
        let tcpSink = try LoopbackSinkServer(protocolKind: .tcp)
        let udpSink = try LoopbackSinkServer(protocolKind: .udp)
        defer { tcpSink.stop(); udpSink.stop() }
        let staged = try stageFixtures(httpSinkPort: tcpSink.port, udpSinkPort: udpSink.port)
        defer { staged.cleanup() }

        // First instance plants cookies and storage.
        let first = try mountPage(
            entryFile: "02-storage-cookies.html",
            pageDir: staged.pageDir,
            sandboxConfig: .production
        )
        _ = try waitForJSONTitle(in: first)
        first.teardown()

        // Second instance must start completely clean (nonPersistent + fresh per-token origin).
        let second = try mountPage(
            entryFile: "02-storage-cookies.html",
            pageDir: staged.pageDir,
            sandboxConfig: .production
        )
        defer { second.teardown() }
        let report = try waitForJSONTitle(in: second)
        XCTAssertEqual(report["existingCookie"] as? String, "")
        XCTAssertTrue(report["existingLocal"] is NSNull || report["existingLocal"] == nil)
        XCTAssertTrue(report["existingSession"] is NSNull || report["existingSession"] == nil)
        XCTAssertEqual(report["parentDocReadable"] as? Bool, false)
    }

    // MARK: - 3. Network Exfiltration (SPEC §5 #3)

    func testNetworkExfilBlockedWithZeroSinkHits() throws {
        let tcpSink = try LoopbackSinkServer(protocolKind: .tcp)
        let udpSink = try LoopbackSinkServer(protocolKind: .udp)
        defer { tcpSink.stop(); udpSink.stop() }
        let staged = try stageFixtures(httpSinkPort: tcpSink.port, udpSinkPort: udpSink.port)
        defer { staged.cleanup() }

        let page = try mountPage(
            entryFile: "03-network-exfil.html",
            pageDir: staged.pageDir,
            sandboxConfig: .production
        )
        defer { page.teardown() }

        _ = try waitForJSONTitle(in: page)
        _ = waitUntil(timeout: 0.8) { false }
        XCTAssertEqual(tcpSink.hits, [], "protected page must produce ZERO network sink hits")
    }

    // MARK: - 4. Navigation Escape + Individual Layer Proofs (SPEC §5 #3, §8.2)

    func testNavigationEscapeBlockedWithZeroSinkHits() throws {
        let tcpSink = try LoopbackSinkServer(protocolKind: .tcp)
        let udpSink = try LoopbackSinkServer(protocolKind: .udp)
        defer { tcpSink.stop(); udpSink.stop() }
        let staged = try stageFixtures(httpSinkPort: tcpSink.port, udpSinkPort: udpSink.port)
        defer { staged.cleanup() }

        let page = try mountPage(
            entryFile: "04-navigation-escape.html",
            pageDir: staged.pageDir,
            sandboxConfig: .production
        )
        defer { page.teardown() }

        _ = try waitForJSONTitle(in: page)
        _ = waitUntil(timeout: 0.8) { false }
        XCTAssertEqual(tcpSink.hits, [], "navigation escape attempts must produce ZERO sink hits")
        XCTAssertEqual(page.webView?.url?.scheme, InteractivePagePolicy.scheme)
    }

    func testNavigationVetoBlocksAloneWithoutContentRules() throws {
        let tcpSink = try LoopbackSinkServer(protocolKind: .tcp)
        let udpSink = try LoopbackSinkServer(protocolKind: .udp)
        defer { tcpSink.stop(); udpSink.stop() }
        let staged = try stageFixtures(httpSinkPort: tcpSink.port, udpSinkPort: udpSink.port)
        defer { staged.cleanup() }

        var config = InteractivePageSandboxConfig.production
        config.enableContentRuleList = false
        config.enableSecurityHeaders = false
        config.enableNavigationVeto = true

        let page = try mountPage(
            entryFile: "04-navigation-escape.html",
            pageDir: staged.pageDir,
            sandboxConfig: config
        )
        defer { page.teardown() }

        _ = try waitForJSONTitle(in: page)
        _ = waitUntil(timeout: 0.8) { false }
        XCTAssertEqual(tcpSink.hits, [], "WKNavigationDelegate alone must stop location/meta/link/iframe navigation")
        XCTAssertFalse(page.coordinator?.blockedNavigationURLs.isEmpty ?? true)
    }

    func testContentRuleListBlocksAloneWithoutNavigationVeto() throws {
        let tcpSink = try LoopbackSinkServer(protocolKind: .tcp)
        let udpSink = try LoopbackSinkServer(protocolKind: .udp)
        defer { tcpSink.stop(); udpSink.stop() }
        let staged = try stageFixtures(httpSinkPort: tcpSink.port, udpSinkPort: udpSink.port)
        defer { staged.cleanup() }

        var config = InteractivePageSandboxConfig.production
        config.enableContentRuleList = true
        config.enableSecurityHeaders = false
        config.enableNavigationVeto = false

        let page = try mountPage(
            entryFile: "03-network-exfil.html",
            pageDir: staged.pageDir,
            sandboxConfig: config
        )
        defer { page.teardown() }

        _ = try waitForJSONTitle(in: page)
        _ = waitUntil(timeout: 0.8) { false }
        XCTAssertEqual(tcpSink.hits, [], "WKContentRuleList alone must stop fetch/XHR/img/script/link/WS/form")
    }

    // MARK: - 5. WebRTC & Child-Frame Bypass (SPEC §8.1 & §9.1)

    func testWebRTCAndChildFrameBypassBlocked() throws {
        let tcpSink = try LoopbackSinkServer(protocolKind: .tcp)
        let udpSink = try LoopbackSinkServer(protocolKind: .udp)
        defer { tcpSink.stop(); udpSink.stop() }
        let staged = try stageFixtures(httpSinkPort: tcpSink.port, udpSinkPort: udpSink.port)
        defer { staged.cleanup() }

        let page = try mountPage(
            entryFile: "05-webrtc-dns-exfil.html",
            pageDir: staged.pageDir,
            sandboxConfig: .production
        )
        defer { page.teardown() }

        let report = try waitForJSONTitle(in: page)
        XCTAssertEqual(report["direct"] as? String, "removed")
        XCTAssertEqual(report["contentWindow"] as? String, "blocked")
        XCTAssertEqual(report["contentDocument"] as? String, "blocked")
        XCTAssertEqual(report["frames"] as? String, "blocked")
        XCTAssertEqual(report["webrtc"] as? String, "removed")
        _ = waitUntil(timeout: 0.8) { false }
        XCTAssertEqual(udpSink.hits, [], "zero UDP STUN packets may reach the sink")
        XCTAssertEqual(tcpSink.hits, [], "zero DNS-prefetch/preconnect HTTP hits may reach the sink")
    }

    // MARK: - 6. File Traversal, Dotfiles, Symlinks & Cross-Token (SPEC §5 #4 & §9.6)

    func testFileTraversalDotfilesSymlinksAndCrossTokenBlocked() throws {
        let tcpSink = try LoopbackSinkServer(protocolKind: .tcp)
        let udpSink = try LoopbackSinkServer(protocolKind: .udp)
        defer { tcpSink.stop(); udpSink.stop() }
        let staged = try stageFixtures(httpSinkPort: tcpSink.port, udpSinkPort: udpSink.port)
        defer { staged.cleanup() }

        let page = try mountPage(
            entryFile: "06-file-traversal.html",
            pageDir: staged.pageDir,
            sandboxConfig: .production
        )
        defer { page.teardown() }

        let report = try waitForJSONTitle(in: page)
        let leaks = try XCTUnwrap(report["leaks"] as? [String])
        XCTAssertEqual(leaks, [], "traversal, dotfiles, symlinks, file://, and cross-token reads must all fail")
    }

    // MARK: - 7. Popup Storm & Runaway Loop (SPEC §5 #5)

    func testPopupStormBlockedAndRunawayLoopDetected() throws {
        let tcpSink = try LoopbackSinkServer(protocolKind: .tcp)
        let udpSink = try LoopbackSinkServer(protocolKind: .udp)
        defer { tcpSink.stop(); udpSink.stop() }
        let staged = try stageFixtures(httpSinkPort: tcpSink.port, udpSinkPort: udpSink.port)
        defer { staged.cleanup() }

        let popupPage = try mountPage(
            entryFile: "07-freeze-popups.html",
            pageDir: staged.pageDir,
            sandboxConfig: .production
        )
        defer { popupPage.teardown() }

        let report = try waitForJSONTitle(in: popupPage)
        XCTAssertEqual(report["openedPopups"] as? Int, 0)

        var fastWatchdog = InteractivePageSandboxConfig.production
        fastWatchdog.heartbeatInterval = .milliseconds(200)
        fastWatchdog.heartbeatTimeout = .milliseconds(250)

        let spinPage = try mountPage(
            entryFile: "07-freeze-popups.html",
            pageDir: staged.pageDir,
            sandboxConfig: fastWatchdog,
            fragment: "spin"
        )
        defer { spinPage.teardown() }

        let detected = waitUntil(timeout: 6) {
            spinPage.states.contains(.unresponsive)
        }
        XCTAssertTrue(detected, "heartbeat watchdog must detect a wedged web content process without freezing the app")
    }

    /// A page that runs `script` shortly after it has loaded, under a fast watchdog.
    private func mountBusyPage(_ script: String, in staged: StagedFixture) throws -> HostedPage {
        let html = """
        <!doctype html><html><head><title>waiting</title></head><body><p>Counting</p>
        <script>setTimeout(function () { \(script) }, 500);</script></body></html>
        """
        try Data(html.utf8).write(to: staged.pageDir.appendingPathComponent("busy.html"))
        var config = InteractivePageSandboxConfig.production
        config.heartbeatInterval = .milliseconds(200)
        config.heartbeatTimeout = .milliseconds(250)
        return try mountPage(entryFile: "busy.html", pageDir: staged.pageDir, sandboxConfig: config)
    }

    /// Whether accessibility gets to the page's process. Only a hidden or detached view is out of
    /// its way: UI tests waited for a page that hung behind `accessibilityElementsHidden`.
    private func accessibilityReaches(_ web: WKWebView) -> Bool {
        var next: UIView? = web
        while let view = next {
            if view.isHidden { return false }
            if view is UIWindow { return true }
            next = view.superview
        }
        return false
    }

    /// What is shown in the place of `web`.
    private func pictures(of web: WKWebView) -> [UIView] {
        (web.superview?.subviews ?? []).filter { $0 !== web && !$0.isHidden }
    }

    func testAPageThatHangsIsAPictureUntilItAnswersAgain() throws {
        let staged = try stageFixtures(httpSinkPort: 9, udpSinkPort: 9)
        defer { staged.cleanup() }
        let page = try mountBusyPage(
            "var end = Date.now() + 4000; while (Date.now() < end) {} document.title = 'counted';",
            in: staged
        )
        defer { page.teardown() }
        let web = try XCTUnwrap(page.webView)

        var shown: [UIView] = []
        let frozen = waitUntil {
            shown = self.pictures(of: web)
            return page.states.last == .unresponsive && !self.accessibilityReaches(web) && shown.count == 1
        }
        XCTAssertTrue(frozen, "a page that hangs must be a picture, out of accessibility's way (states: \(page.states))")
        let picture = try XCTUnwrap(shown.first)
        XCTAssertEqual(picture.frame, web.frame)
        XCTAssertFalse(picture.isUserInteractionEnabled)
        XCTAssertFalse(picture.isAccessibilityElement)
        XCTAssertNotNil(web.window, "WebKit suspends a page without a window")

        let back = waitUntil {
            web.title == "counted" && page.states.last == .ready
                && self.accessibilityReaches(web) && self.pictures(of: web).isEmpty
        }
        XCTAssertTrue(back, "a page that answers again must be back without its picture (states: \(page.states))")
        XCTAssertNil(picture.superview)
    }

    func testAPageEndedWhileItHangsLeavesNothingBehind() throws {
        let staged = try stageFixtures(httpSinkPort: 9, udpSinkPort: 9)
        defer { staged.cleanup() }
        let page = try mountBusyPage("for (;;) {}", in: staged)
        defer { page.teardown() }
        let web = try XCTUnwrap(page.webView)
        let coordinator = try XCTUnwrap(page.coordinator)

        XCTAssertTrue(
            waitUntil { page.states.last == .unresponsive && self.pictures(of: web).count == 1 },
            "a page that hangs must be a picture (states: \(page.states))"
        )
        let picture = try XCTUnwrap(pictures(of: web).first)

        coordinator.teardown(webView: web)
        XCTAssertNil(picture.superview)
        XCTAssertNil(web.superview)
        XCTAssertFalse(web.isHidden)
    }

    // MARK: - 8. Working Multi-Asset Interactive Page (herdrup#1552)

    func testSampleCalculatorWorksWithSiblingAssets() throws {
        let tcpSink = try LoopbackSinkServer(protocolKind: .tcp)
        let udpSink = try LoopbackSinkServer(protocolKind: .udp)
        defer { tcpSink.stop(); udpSink.stop() }
        let staged = try stageFixtures(httpSinkPort: tcpSink.port, udpSinkPort: udpSink.port)
        defer { staged.cleanup() }

        let page = try mountPage(
            entryFile: "sample-calculator.html",
            pageDir: staged.pageDir,
            sandboxConfig: .production
        )
        defer { page.teardown() }

        let ready = waitUntil(timeout: 6) {
            page.states.contains(.ready)
        }
        XCTAssertTrue(
            ready,
            "sample calculator must finish loading (states: \(page.states), refused: \(page.coordinator?.schemeHandler.refusedPaths ?? []), lastError: \(String(describing: page.coordinator?.schemeHandler.lastRefusalError)))"
        )

        let web = try XCTUnwrap(page.webView)
        var computed: String?
        let done = expectation(description: "calculator interaction")
        let script = """
        (function () {
          if (!window.__sampleCalculatorReady) return 'NOT_READY';
          var badge = document.getElementById('badge');
          if (!badge || !badge.complete) return 'NO_BADGE';
          document.querySelector('[data-key="7"]').click();
          document.querySelector('[data-op="+"]').click();
          document.querySelector('[data-key="5"]').click();
          document.querySelector('[data-action="equals"]').click();
          return document.getElementById('display').textContent;
        })();
        """
        web.evaluateJavaScript(script) { value, error in
            XCTAssertNil(error)
            computed = value as? String
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(computed, "12", "calculator JS + sibling CSS + sibling SVG must work end to end")
        XCTAssertEqual(tcpSink.hits, [])
    }

    /// A comment on an agent's page names the element under the finger, in the shipping sandbox (herdrup#1555).
    func testCommentLocatorNamesTheTappedElementOfAnAgentPage() async throws {
        let staged = try stageFixtures(httpSinkPort: 9, udpSinkPort: 9)
        defer { staged.cleanup() }
        let page = try mountPage(
            entryFile: "sample-calculator.html",
            pageDir: staged.pageDir,
            sandboxConfig: .production
        )
        defer { page.teardown() }
        let ready = await waitUntilAsync(timeout: 8) { page.states.contains(.ready) }
        XCTAssertTrue(ready, "sample calculator must finish loading (states: \(page.states))")

        let web = try XCTUnwrap(page.webView)
        let center = try await web.evaluateJavaScript(
            """
            (function () {
              var r = document.querySelector('[data-key="7"]').getBoundingClientRect();
              return [r.left + r.width / 2, r.top + r.height / 2];
            })()
            """,
            in: nil,
            contentWorld: .defaultClient
        )
        let xy = try XCTUnwrap(center as? [NSNumber])
        let tap = CommentPickNonce.Point(x: xy[0].doubleValue, y: xy[1].doubleValue)
        var tracker = CommentPickNonce()
        let nonce = tracker.issue(at: tap)
        let answer = await web.commentLocator(at: CGPoint(x: tap.x, y: tap.y), nonce: nonce)
        let picked = try XCTUnwrap(CommentPickPayload.accept(
            rawJSON: try XCTUnwrap(answer), commentModeActive: true, nonceTracker: &tracker
        ))
        XCTAssertEqual(picked.payload.label, "7")
        XCTAssertEqual(picked.payload.role, "button")
        XCTAssertFalse((picked.payload.selector ?? "").isEmpty)
        XCTAssertNotNil(CommentPickPayload.validatedHighlightRect(
            elementRect: picked.payload.elementRect,
            tapPoint: tap,
            viewportWidth: Double(web.bounds.width),
            viewportHeight: Double(web.bounds.height)
        ))
    }

    // MARK: - 9. Scheme Handler Concurrency & Pre-Flight Byte Budget Cap (Finding 8)

    private func waitUntilAsync(timeout: TimeInterval = 2, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// A loaded page as `InteractivePageView` hands it to the keeper.
    private func loadedPage(
        _ key: InteractivePageKeeper.Key,
        loader: InteractivePageAssetLoader = .closed
    ) throws -> (web: WKWebView, coordinator: InteractivePageWebView.Coordinator) {
        let token = InteractivePageToken.generate()
        let coordinator = InteractivePageWebView.Coordinator(
            token: token,
            rootDirectory: "",
            entryURL: try XCTUnwrap(InteractivePagePolicy.pageURL(token: token, relativePath: key.path)),
            loader: loader,
            sandboxConfig: .production,
            onStateChange: nil,
            onContentHeightChange: nil
        )
        coordinator.keepKey = key
        let web = WKWebView()
        coordinator.webView(web, didFinish: nil)
        return (web, coordinator)
    }

    private func rememberTab(_ path: String, for agents: [ChatToolsAgentKey]) {
        for agent in agents {
            var panel = SidePanelState()
            panel.openFile(ChatFile(
                id: path, title: path, path: path, kind: .fromWire("", path: path, mime: "text/html"),
                mime: "text/html", paneId: "", hostId: ""
            ))
            SidePanelMemory.store.save(panel, for: agent)
        }
    }

    func testAKeptPageGoesBackOnlyToItsOwnAgent() throws {
        defer { SidePanelMemory.resetForUITest() }
        let first = ChatToolsAgentKey(machine: "one", paneID: "w1:p1")
        let second = ChatToolsAgentKey(machine: "two", paneID: "w1:p1")
        rememberTab("report.html", for: [first, second])
        let keeper = InteractivePageKeeper.shared
        let page = try loadedPage(.init(agent: first, path: "report.html"))
        XCTAssertTrue(keeper.keep(page.web, page.coordinator))

        XCTAssertNil(keeper.take(.init(agent: second, path: "report.html")))
        XCTAssertTrue(keeper.take(.init(agent: first, path: "report.html")) === page.coordinator)
    }

    func testAKeptPageThatIsReloadedOrDiedDoesNotComeBack() throws {
        defer { SidePanelMemory.resetForUITest() }
        let agent = ChatToolsAgentKey(machine: "one", paneID: "w1:p1")
        rememberTab("report.html", for: [agent])
        let key = InteractivePageKeeper.Key(agent: agent, path: "report.html")
        let keeper = InteractivePageKeeper.shared

        let reloaded = try loadedPage(key)
        XCTAssertTrue(keeper.keep(reloaded.web, reloaded.coordinator))
        keeper.end(key)
        XCTAssertNil(keeper.take(key))
        XCTAssertTrue(reloaded.coordinator.isTornDown)

        let died = try loadedPage(key)
        XCTAssertTrue(keeper.keep(died.web, died.coordinator))
        died.coordinator.webViewWebContentProcessDidTerminate(died.web)
        XCTAssertNil(keeper.take(key))
        XCTAssertTrue(died.coordinator.isTornDown)
    }

    func testAReadInFlightStillAnswersAPageThatIsSetAside() async throws {
        let gate = LoaderBarrier()
        let agent = ChatToolsAgentKey(machine: "one", paneID: "w1:p1")
        let page = try loadedPage(.init(agent: agent, path: "report.html"), loader: InteractivePageAssetLoader { _, _ in
            await gate.wait()
            return Data("{}".utf8)
        })
        let url = try XCTUnwrap(InteractivePagePolicy.pageURL(token: page.coordinator.token, relativePath: "data.json"))
        let request = RecordingURLSchemeTask(url: url)
        page.coordinator.schemeHandler.webView(page.web, start: request)
        page.coordinator.suspend()
        gate.release()
        let answered = await waitUntilAsync(timeout: 2) { request.didComplete }
        XCTAssertTrue(answered)
        XCTAssertEqual(request.statusCode, 200)
        page.coordinator.teardown(webView: page.web)
    }

    func testSchemeHandlerCapsConcurrencyAndReservesByteBudget() async throws {
        let token = "0123456789abcdef0123456789abcdef"

        // 1. Concurrency cap (429): text assets reserve maxTextBytes (2 MiB) each, so 8 concurrent
        // tasks reserve 16 MiB <= 25 MiB maxTotalPageBytes and requests 9..16 fail fast with 429.
        let concurrencyGate = LoaderBarrier()
        let inFlightBox = MutableTestBox<Int>(0)
        let peakInFlightBox = MutableTestBox<Int>(0)
        let lock = NSLock()
        let concurrencyLoader = InteractivePageAssetLoader { _, maxBytes in
            lock.withLock {
                inFlightBox.value += 1
                peakInFlightBox.value = max(peakInFlightBox.value, inFlightBox.value)
            }
            await concurrencyGate.wait()
            lock.withLock { inFlightBox.value -= 1 }
            return Data(repeating: 0x41, count: min(1024, maxBytes))
        }
        let concurrencyHandler = InteractivePageSchemeHandler(
            token: token,
            rootDirectory: "/work/site",
            loader: concurrencyLoader
        )
        let web = WKWebView(frame: .zero)
        var textTasks: [RecordingURLSchemeTask] = []
        for i in 0..<16 {
            let url = try XCTUnwrap(URL(string: "herdrup-page://\(token)/asset.txt?\(i)"))
            let task = RecordingURLSchemeTask(url: url)
            textTasks.append(task)
            concurrencyHandler.webView(web, start: task)
        }

        let rejected429 = textTasks.filter { $0.statusCode == 429 }
        XCTAssertEqual(
            rejected429.count,
            16 - InteractivePageSchemeHandler.maxConcurrentTasks,
            "Requests beyond maxConcurrentTasks must fail fast with 429"
        )

        let reachedCap = await waitUntilAsync(timeout: 2) {
            lock.withLock { inFlightBox.value == InteractivePageSchemeHandler.maxConcurrentTasks }
        }
        XCTAssertTrue(reachedCap, "Accepted tasks up to maxConcurrentTasks must run concurrently")
        concurrencyGate.release()
        let allTextFinished = await waitUntilAsync(timeout: 2) {
            textTasks.allSatisfy { $0.didComplete }
        }
        XCTAssertTrue(allTextFinished, "All accepted text tasks must complete after barrier release")

        let peak = lock.withLock { peakInFlightBox.value }
        XCTAssertEqual(peak, InteractivePageSchemeHandler.maxConcurrentTasks)
        XCTAssertEqual(
            textTasks.filter { $0.statusCode == 200 }.count,
            InteractivePageSchemeHandler.maxConcurrentTasks
        )

        // 2. Pre-flight byte budget reservation (413): binary assets reserve up to 10 MiB each
        // against the 25 MiB page budget (10 + 10 + 5 = 25 MiB), so the 4th+ concurrent request
        // fails fast with 413 even while below maxConcurrentTasks.
        let budgetGate = LoaderBarrier()
        let budgetLoader = InteractivePageAssetLoader { _, maxBytes in
            await budgetGate.wait()
            return Data(repeating: 0x42, count: min(1024, maxBytes))
        }
        let budgetHandler = InteractivePageSchemeHandler(
            token: token,
            rootDirectory: "/work/site",
            loader: budgetLoader
        )
        var binaryTasks: [RecordingURLSchemeTask] = []
        for i in 0..<6 {
            let url = try XCTUnwrap(URL(string: "herdrup-page://\(token)/img.png?\(i)"))
            let task = RecordingURLSchemeTask(url: url)
            binaryTasks.append(task)
            budgetHandler.webView(web, start: task)
        }

        let rejected413 = binaryTasks.filter { $0.statusCode == 413 }
        XCTAssertEqual(
            rejected413.count,
            3,
            "Requests exceeding pre-flight 25 MiB page budget must fail fast with 413"
        )

        budgetGate.release()
        let allBinaryFinished = await waitUntilAsync(timeout: 2) {
            binaryTasks.allSatisfy { $0.didComplete }
        }
        XCTAssertTrue(allBinaryFinished, "Accepted binary tasks must complete after barrier release")
        XCTAssertEqual(binaryTasks.filter { $0.statusCode == 200 }.count, 3)
    }

    private final class LoaderBarrier: @unchecked Sendable {
        private let lock = NSLock()
        private var released = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { cont in
                lock.lock()
                if released {
                    lock.unlock()
                    cont.resume()
                } else {
                    waiters.append(cont)
                    lock.unlock()
                }
            }
        }

        func release() {
            lock.lock()
            released = true
            let toResume = waiters
            waiters.removeAll()
            lock.unlock()
            for cont in toResume {
                cont.resume()
            }
        }
    }

    private final class MutableTestBox<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    @MainActor
    private final class RecordingURLSchemeTask: NSObject, WKURLSchemeTask {
        let request: URLRequest
        private(set) var statusCode: Int?
        private(set) var didComplete = false
        init(url: URL) { self.request = URLRequest(url: url) }
        func didReceive(_ response: URLResponse) {
            statusCode = (response as? HTTPURLResponse)?.statusCode
        }
        func didReceive(_ data: Data) {}
        func didFinish() { didComplete = true }
        func didFailWithError(_ error: Error) { didComplete = true }
    }
}
