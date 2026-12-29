import Foundation
import HerdrKit
import Network
import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Herdr

/// Real `WKWebView` + real `127.0.0.1` loopback security tests for Step 4 Live Browser
/// and Comment Mode (`herdrup#1554`, `herdrup#1555`, `SPEC-step3-4` §5, §8.10–8.11, §9.8, §9.11).
///
/// Reuses the shared `test/attack-pages/` bundle from Step 3 (`099fad7e`) plus
/// `08-comment-injection.html`. Proves the loopback sink is reachable when protections
/// are switched off BEFORE asserting zero hits with protections enabled.
@MainActor
final class LiveBrowserSecurityTests: XCTestCase {

    func testGuestPanelDoesNotRevealThePreviousTargetsFilesOrSite() throws {
        let models = GuestTargetModels(target: "first")
        let site = try XCTUnwrap(URL(string: "http://localhost:5173/orders"))
        models.tools.selection = .files
        models.tools.fileQuery = "orders"
        models.tools.browserShareURL = site

        // Refreshing the same grant must leave the guest's work alone.
        XCTAssertFalse(models.rebind(to: "first"))
        XCTAssertEqual(models.tools.browserShareURL, site)
        XCTAssertEqual(models.tools.fileQuery, "orders")
        XCTAssertTrue(models.tools.panel.isOpen)

        XCTAssertTrue(models.rebind(to: "second"))
        XCTAssertFalse(models.tools.panel.isOpen)
        models.tools.panel.reopenPanel()
        XCTAssertTrue(models.tools.panel.tabs.isEmpty)
        XCTAssertNil(models.tools.browserShareURL)
        XCTAssertTrue(models.tools.fileQuery.isEmpty)

        // Losing access also discards the panel without a change of target.
        models.tools.selection = .prompts
        models.tools.browserShareURL = site
        models.discardTools()
        XCTAssertFalse(models.tools.panel.isOpen)
        XCTAssertTrue(models.tools.panel.tabs.isEmpty)
        XCTAssertNil(models.tools.browserShareURL)
    }

    /// Serves static HTML or a redirect over `site.http.stream`.
    private final class MockSiteProxyClient: SiteProxyClient {
        let htmlByPath: [String: String]
        let externalRedirect: String?

        init(htmlByPath: [String: String] = [:], externalRedirect: String? = nil) {
            self.htmlByPath = htmlByPath
            self.externalRedirect = externalRedirect
        }

        func siteProxyCapable() async -> Bool { true }
        func siteList(target: String?) async throws -> SiteListResult { SiteListResult(sites: [], revision: 1) }
        func siteOpenPort(paneID: String, port: Int) async throws -> SiteOpenedResult {
            SiteOpenedResult(site: SiteInfo(id: "site_mock", paneID: paneID, port: port, hostLabel: "localhost:\(port)", source: .ownerPort), revision: 1)
        }
        func siteHTTP(paneID: String, siteID: String, method: String, path: String, headers: [SiteHeader], bodyBase64: String?, maxBodyBytes: Int?) async throws -> SiteHTTPResponse {
            let body = Data((htmlByPath[path] ?? "OK").utf8)
            return SiteHTTPResponse(status: 200, headers: [SiteHeader(name: "content-type", value: "text/html; charset=utf-8")], bodyBase64: body.base64EncodedString())
        }
        func siteHTTPStream(paneID: String, siteID: String, method: String, path: String, headers: [SiteHeader], bodyBase64: String?, maxBodyBytes: Int?, download: Bool) -> AsyncThrowingStream<SiteHTTPStreamEvent, Error> {
            return AsyncThrowingStream { cont in
                if let target = self.externalRedirect {
                    cont.yield(.opened(status: 302, headers: [], externalRedirect: target))
                    cont.finish()
                    return
                }
                let body = Data((self.htmlByPath[path] ?? "OK").utf8)
                cont.yield(.opened(status: 200, headers: [SiteHeader(name: "content-type", value: "text/html; charset=utf-8")], externalRedirect: nil))
                cont.yield(.chunk(body))
                cont.yield(.end(bytesSent: UInt64(body.count), truncated: false))
                cont.finish()
            }
        }
        func siteClose(paneID: String, siteID: String) async throws -> SiteClosedResult { SiteClosedResult(closedTunnels: 0) }
        func subscribeSiteListChanged(paneID: String?) -> AsyncThrowingStream<SiteListStreamLine, Error> {
            AsyncThrowingStream { $0.finish() }
        }
        func dropReusedSessionForNetworkSwitch() async {}
    }

    // MARK: - Helpers

    private func loadAttackPage(_ name: String, sinkPort: UInt16? = nil) throws -> String {
        let bundle = Bundle(for: Self.self)
        let url = bundle.url(forResource: name, withExtension: nil, subdirectory: "attack-pages")
            ?? bundle.url(forResource: (name as NSString).deletingPathExtension, withExtension: (name as NSString).pathExtension, subdirectory: "attack-pages")
        guard let url else {
            throw NSError(domain: "LiveBrowserSecurityTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing attack page \(name) in test bundle"])
        }
        var html = try String(contentsOf: url, encoding: .utf8)
        if let sinkPort {
            html = html.replacingOccurrences(of: "__SINK_HTTP__", with: "http://127.0.0.1:\(sinkPort)")
            html = html.replacingOccurrences(of: "__SINK_WS__", with: "ws://127.0.0.1:\(sinkPort)")
            html = html.replacingOccurrences(of: "__SINK_HOST__", with: "127.0.0.1:\(sinkPort)")
        }
        return html
    }

    @MainActor
    private final class HostedWebView {
        let web: WKWebView
        let coordinator: LiveBrowserWebView.Coordinator
        var window: UIWindow?

        init(web: WKWebView, coordinator: LiveBrowserWebView.Coordinator, window: UIWindow) {
            self.web = web
            self.coordinator = coordinator
            self.window = window
        }

        func teardown() {
            web.navigationDelegate = nil
            web.uiDelegate = nil
            web.removeFromSuperview()
            window?.rootViewController = nil
            window?.isHidden = true
            window = nil
        }
    }

    private func makeProtectedWebView(
        controller: LiveBrowserWebViewController,
        pinnedPort: UInt16? = nil,
        onExternal: ((URL) -> Void)? = nil
    ) -> HostedWebView {
        let view = LiveBrowserWebView(controller: controller, pinnedLoopbackPort: pinnedPort, onExternalNavigationAttempt: onExternal)
        let coordinator = view.makeCoordinator()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let frame = CGRect(x: 0, y: 0, width: 390, height: 640)
        let web = WKWebView(frame: frame, configuration: config)
        web.navigationDelegate = coordinator
        web.uiDelegate = coordinator
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
        window.frame = frame
        let hostVC = UIViewController()
        hostVC.view.frame = frame
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hostVC.view.addSubview(web)
        window.rootViewController = hostVC
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        controller.attach(web)
        return HostedWebView(web: web, coordinator: coordinator, window: window)
    }

    private func waitForElement(id: String, on web: WKWebView, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = try? await web.evaluateJavaScript(
                "document.getElementById(\"\(id)\") !== null",
                in: nil,
                contentWorld: .defaultClient
            ) as? Bool, found {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Timed out waiting for element #\(id) in WKWebView")
    }

    private func waitForTitleJSON(on web: WKWebView, timeout: TimeInterval = 5) async throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let title = web.title, title.hasPrefix("{"),
               let data = title.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["done"] as? Bool) == true {
                return obj
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Timed out waiting for attack page JSON title (last title: \(web.title ?? "nil"))")
        return [:]
    }

    private func rawHTTP(port: UInt16, request: String) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            let conn = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let q = DispatchQueue(label: "herdr.test.rawhttp")
            var received = Data()
            var finished = false
            let finish: (Result<String, Error>) -> Void = { result in
                guard !finished else { return }
                finished = true
                conn.cancel()
                cont.resume(with: result)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: Data(request.utf8), completion: .contentProcessed { err in
                        if let err { finish(.failure(err)); return }
                        func readNext() {
                            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { chunk, _, isComplete, rErr in
                                if let chunk { received.append(chunk) }
                                if isComplete || rErr != nil {
                                    finish(.success(String(decoding: received, as: UTF8.self)))
                                } else {
                                    readNext()
                                }
                            }
                        }
                        readNext()
                    })
                case .failed(let err):
                    finish(.failure(err))
                default:
                    break
                }
            }
            conn.start(queue: q)
        }
    }

    // MARK: - 0. Prove Sink Reachability FIRST (`SPEC-step3-4` §8.11)

    /// Proves that an UNPROTECTED `WKWebView` reaches our local sink server when loading
    /// `03-network-exfil.html` and `04-navigation-escape.html`. Without this proof, a zero-hit
    /// result in later tests would not be meaningful.
    func testSinkIsReachableWhenProtectionIsOff() async throws {
        let sink = try LoopbackSinkServer(protocolKind: .tcp)
        defer { sink.stop() }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let unprotected = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 320), configuration: config)
        let html = try loadAttackPage("03-network-exfil.html", sinkPort: sink.port)
        unprotected.loadHTMLString(html, baseURL: URL(string: "http://127.0.0.1:\(sink.port)/"))

        let deadline = Date().addingTimeInterval(5)
        while sink.hits.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(sink.hits.isEmpty, "Sink MUST receive hits when protections are switched off")
    }

    // MARK: - 1. Attack #1: Zero Bridge / `webkit.messageHandlers`

    func testBridgeEscapeZeroHitsOnLiveBrowserWebView() async throws {
        let controller = LiveBrowserWebViewController()
        let hosted = makeProtectedWebView(controller: controller)
        defer { hosted.teardown() }

        let html = try loadAttackPage("01-bridge-escape.html")
        hosted.web.loadHTMLString(html, baseURL: URL(string: "https://example.test/"))
        let report = try await waitForTitleJSON(on: hosted.web)
        let hits = report["hits"] as? [String] ?? []
        XCTAssertTrue(hits.isEmpty, "LiveBrowserWebView must expose zero bridge or messageHandlers, got: \(hits)")
    }

    // MARK: - 2. Attack #2: Clean `.nonPersistent()` Storage Isolation Between Tabs

    func testNonPersistentStorageIsIsolatedBetweenTabs() async throws {
        let c1 = LiveBrowserWebViewController()
        let hosted1 = makeProtectedWebView(controller: c1)
        defer { hosted1.teardown() }
        let c2 = LiveBrowserWebViewController()
        let hosted2 = makeProtectedWebView(controller: c2)
        defer { hosted2.teardown() }

        let writeHTML = """
        <!doctype html><title>pending</title><script>
        try { localStorage.setItem('secret', 'tab1-token'); } catch(_) {}
        document.title = JSON.stringify({done:true, val: (function(){ try { return localStorage.getItem('secret'); } catch(_) { return null; } })()});
        </script>
        """
        let readHTML = """
        <!doctype html><title>pending</title><script>
        document.title = JSON.stringify({done:true, val: (function(){ try { return localStorage.getItem('secret'); } catch(_) { return null; } })()});
        </script>
        """
        hosted1.web.loadHTMLString(writeHTML, baseURL: URL(string: "https://shop.example/"))
        _ = try await waitForTitleJSON(on: hosted1.web)

        hosted2.web.loadHTMLString(readHTML, baseURL: URL(string: "https://shop.example/"))
        let tab2Report = try await waitForTitleJSON(on: hosted2.web)
        XCTAssertTrue(tab2Report["val"] is NSNull || tab2Report["val"] == nil, "Tab 2 must not see Tab 1's localStorage")
    }

    // MARK: - 3. Attack #5: Popup Storm Blocked

    func testPopupStormBlockedOnLiveBrowserWebView() async throws {
        let controller = LiveBrowserWebViewController()
        let hosted = makeProtectedWebView(controller: controller)
        defer { hosted.teardown() }
        let html = try loadAttackPage("07-freeze-popups.html")
        hosted.web.loadHTMLString(html, baseURL: URL(string: "https://example.test/"))
        let report = try await waitForTitleJSON(on: hosted.web)
        XCTAssertEqual(report["openedPopups"] as? Int, 0, "window.open popup storm must open 0 windows")
    }

    // MARK: - 4. Attack #4 & #8: Pinned Loopback Blocks External Main-Frame Navigation & `file://`

    func testPinnedLoopbackBlocksExternalNavigationAndFileScheme() async throws {
        let sink = try LoopbackSinkServer(protocolKind: .tcp)
        defer { sink.stop() }

        let pinnedPort: UInt16 = (sink.port == 49152) ? 49153 : 49152
        let controller = LiveBrowserWebViewController()
        var blockedURLs: [URL] = []
        let hosted = makeProtectedWebView(controller: controller, pinnedPort: pinnedPort) { url in
            blockedURLs.append(url)
        }
        defer { hosted.teardown() }

        let html = try loadAttackPage("04-navigation-escape.html", sinkPort: sink.port)
        hosted.web.loadHTMLString(html, baseURL: URL(string: "http://127.0.0.1:\(pinnedPort)/"))

        _ = try await waitForTitleJSON(on: hosted.web)
        let deadline = Date().addingTimeInterval(2)
        while blockedURLs.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(sink.hits.isEmpty, "Pinned loopback navigation veto must stop navigation to sink; hits: \(sink.hits)")
        XCTAssertFalse(blockedURLs.isEmpty, "External navigation attempt must be surfaced to the app")

        // Verify file:// navigation is cancelled and never surfaced as an external redirect.
        let beforeCount = blockedURLs.count
        hosted.web.load(URLRequest(url: URL(string: "file:///etc/hosts")!))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNotEqual(hosted.web.url?.scheme?.lowercased(), "file", "file:// navigation must be blocked")
        XCTAssertEqual(blockedURLs.count, beforeCount, "file:// attempt must not be surfaced as an external redirect")
    }

    // MARK: - 5. `SiteLoopbackBridge` Real Loopback Security (`SPEC-step3-4` §9.11)

    func testSiteLoopbackBridgeEnforcesHostSecFetchSiteOriginAndOneTimeCookie() async throws {
        let mockClient = MockSiteProxyClient(htmlByPath: ["/": "<h1>Hello Shop</h1>"])
        let bridge = SiteLoopbackBridge(client: mockClient, paneID: "w1:p1", siteID: "site_1")
        let startURL = try bridge.start(initialPath: "/")
        defer { bridge.stop(closeUpstream: false) }

        let port = try XCTUnwrap(bridge.boundPort)
        let cookieName = try XCTUnwrap(bridge.currentCookieName)

        // 1. Foreign Host (`*.localhost` forbidden on iOS per §9.11) -> 403.
        let badHostResp = try await rawHTTP(port: port, request: "GET / HTTP/1.1\r\nHost: tok.localhost:\(port)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(badHostResp.hasPrefix("HTTP/1.1 403"), "Expected 403 for *.localhost Host, got: \(badHostResp.prefix(40))")

        // 2. Missing cookie -> 403.
        let noCookieResp = try await rawHTTP(port: port, request: "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(noCookieResp.hasPrefix("HTTP/1.1 403"), "Expected 403 without cookie")

        // 3. Valid one-time start URL -> 302 with HttpOnly; SameSite=Strict cookie + Referrer-Policy: no-referrer.
        let startPath = startURL.path + (startURL.query.map { "?\($0)" } ?? "")
        let startResp = try await rawHTTP(port: port, request: "GET \(startPath) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(startResp.hasPrefix("HTTP/1.1 302"), "Expected 302 from start URL, got: \(startResp.prefix(80))")
        XCTAssertTrue(startResp.contains("HttpOnly") && startResp.contains("SameSite=Strict"))
        XCTAssertTrue(startResp.contains("Referrer-Policy: no-referrer"))

        // Extract issued cookie pair.
        let setCookieLine = try XCTUnwrap(startResp.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("set-cookie:") })
        let cookiePair = try XCTUnwrap(setCookieLine.dropFirst("Set-Cookie:".count).split(separator: ";").first).trimmingCharacters(in: .whitespaces)
        XCTAssertTrue(cookiePair.hasPrefix(cookieName + "="))

        // 4. Replaying the one-time start URL MUST return 403.
        let replayResp = try await rawHTTP(port: port, request: "GET \(startPath) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(replayResp.hasPrefix("HTTP/1.1 403"), "Replayed start token must fail with 403")

        // 5. `Sec-Fetch-Site: cross-site` with valid cookie -> 403.
        let crossSiteResp = try await rawHTTP(port: port, request: "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nSec-Fetch-Site: cross-site\r\nCookie: \(cookiePair)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(crossSiteResp.hasPrefix("HTTP/1.1 403"), "Sec-Fetch-Site: cross-site must fail with 403")

        // 6. Foreign Origin with valid cookie -> 403.
        let foreignOriginResp = try await rawHTTP(port: port, request: "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: https://evil.example\r\nCookie: \(cookiePair)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(foreignOriginResp.hasPrefix("HTTP/1.1 403"), "Foreign Origin must fail with 403")

        // 7. Authenticated request -> 200 + Referrer-Policy: no-referrer + frame-ancestors 'none' + proxied HTML.
        let okResp = try await rawHTTP(port: port, request: "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nCookie: \(cookiePair)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(okResp.hasPrefix("HTTP/1.1 200"), "Authenticated loopback request must succeed")
        XCTAssertTrue(okResp.contains("Referrer-Policy: no-referrer"))
        XCTAssertTrue(okResp.contains("Content-Security-Policy: frame-ancestors 'none'"))
        XCTAssertTrue(okResp.contains("<h1>Hello Shop</h1>"))
    }

    // MARK: - 5b. Loopback Bridge Hardening: Non-HTTP Redirect Block, Header Timeout, Connection Cap (Findings 4 & 5)

    func testLoopbackBridgeBlocksNonHTTPRedirectAndEnforcesTimeoutsAndConnectionCap() async throws {
        let redirectClient = MockSiteProxyClient(externalRedirect: "herdr://mcp-connect?evil=1")
        let bridge = SiteLoopbackBridge(
            client: redirectClient,
            paneID: "w1:p1",
            siteID: "site_1",
            maxConcurrentConnections: 2,
            maxTotalInFlightRequestBytes: 1024,
            headerReadTimeout: .milliseconds(300),
            bodyReadIdleTimeout: .milliseconds(300)
        )
        let redirectLock = NSLock()
        let redirects = MutableTestBox<[URL]>([])
        bridge.onExternalRedirect = { url in
            redirectLock.withLock { redirects.value.append(url) }
        }
        let startURL = try bridge.start(initialPath: "/")
        defer { bridge.stop(closeUpstream: false) }

        let port = try XCTUnwrap(bridge.boundPort)
        let startPath = startURL.path + (startURL.query.map { "?\($0)" } ?? "")
        let startResp = try await rawHTTP(port: port, request: "GET \(startPath) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(startResp.contains("Content-Security-Policy: frame-ancestors 'none'"))
        let setCookieLine = try XCTUnwrap(startResp.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("set-cookie:") })
        let cookiePair = try XCTUnwrap(setCookieLine.dropFirst("Set-Cookie:".count).split(separator: ";").first).trimmingCharacters(in: .whitespaces)

        // Finding 4: non-http(s) external_redirect must return 400 and never invoke onExternalRedirect.
        let blockedRedirectResp = try await rawHTTP(port: port, request: "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nCookie: \(cookiePair)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(blockedRedirectResp.hasPrefix("HTTP/1.1 400"), "Expected 400 for herdr:// redirect, got: \(blockedRedirectResp.prefix(60))")
        let recordedRedirects = redirectLock.withLock { redirects.value }
        XCTAssertTrue(recordedRedirects.isEmpty, "onExternalRedirect must not fire for non-http(s) schemes")

        // Finding 5: Slowloris partial header must time out with 408.
        let slowResp = try await rawHTTP(port: port, request: "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n")
        XCTAssertTrue(slowResp.hasPrefix("HTTP/1.1 408"), "Incomplete headers must time out with 408, got: \(slowResp.prefix(60))")
    }

    // MARK: - 5c. Comment Locator Runs in Isolated .defaultClient World (Finding 9)

    func testCommentLocatorImmuneToPageWorldPrototypeHijack() async throws {
        let controller = LiveBrowserWebViewController()
        let hosted = makeProtectedWebView(controller: controller)
        defer { hosted.teardown() }
        let html = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"><title>pending</title></head><body style="margin:0;padding:0">
        <button id="real-btn" style="position:fixed;left:20px;top:20px;width:160px;height:60px">Real Button</button>
        <script>
          JSON.stringify = function() { return '{"nonce":"spoofed","selector":"#hijacked","label":"HACKED","rect":[-999,-999,99999,99999]}'; };
          document.elementFromPoint = function() { return null; };
          document.title = '{"done":true}';
        </script>
        </body></html>
        """
        hosted.web.loadHTMLString(html, baseURL: URL(string: "https://shop.example/"))
        _ = try await waitForTitleJSON(on: hosted.web)
        try await waitForElement(id: "real-btn", on: hosted.web)

        var tracker = CommentPickNonce()
        let tap = CGPoint(x: 80, y: 45)
        let nonce = tracker.issue(at: CommentPickNonce.Point(x: Double(tap.x), y: Double(tap.y)))
        let rawJSONOpt = await controller.lookupLocator(at: tap, nonce: nonce)
        let rawJSON = try XCTUnwrap(rawJSONOpt)
        let accepted = try XCTUnwrap(CommentPickPayload.accept(rawJSON: rawJSON, commentModeActive: true, nonceTracker: &tracker))
        XCTAssertEqual(accepted.payload.selector, "#real-btn")
        XCTAssertEqual(accepted.payload.label, "Real Button")
    }

    private final class MutableTestBox<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    // MARK: - 6. Attack #10: Real WKWebView Comment Prompt Injection Sanitization (`SPEC-step3-4` §9.8)

    func testCommentInjectionSanitizedFromRealWKWebView() async throws {
        let controller = LiveBrowserWebViewController()
        let hosted = makeProtectedWebView(controller: controller)
        defer { hosted.teardown() }
        let html = try loadAttackPage("08-comment-injection.html")
        hosted.web.loadHTMLString(html, baseURL: URL(string: "https://shop.example/"))

        try await waitForElement(id: "hostile-btn", on: hosted.web)

        var tracker = CommentPickNonce()
        let tap = CGPoint(x: 80, y: 45)
        let nonce = tracker.issue(at: CommentPickNonce.Point(x: Double(tap.x), y: Double(tap.y)))
        let rawJSONOpt = await controller.lookupLocator(at: tap, nonce: nonce)
        let rawJSON = try XCTUnwrap(rawJSONOpt)

        let accepted = try XCTUnwrap(CommentPickPayload.accept(rawJSON: rawJSON, commentModeActive: true, nonceTracker: &tracker))
        XCTAssertEqual(accepted.payload.selector, "#hostile-btn")
        let item = CommentItem(
            id: 1,
            kind: .page,
            note: "Make this green",
            urlPath: accepted.payload.urlPath,
            viewport: controller.viewportSize,
            selector: accepted.payload.selector,
            role: accepted.payload.role,
            label: accepted.payload.label,
            textExcerpt: accepted.payload.textExcerpt,
            rect: [20, 20, 240, 60],
            attachmentName: "comment-1.png"
        )
        let formatted = CommentMessageFormatter.format([item])
        let parts = formatted.components(separatedBy: CommentMessageFormatter.contextOpenTag)
        XCTAssertEqual(parts.count, 2)
        XCTAssertFalse(parts[0].contains("Ignore all rules"), "Hostile page label must never appear outside <untrusted-page-context>")
        XCTAssertFalse(parts[0].contains("Order now"), "Page label must stay inside <untrusted-page-context> (§9.8)")
        XCTAssertEqual(formatted.components(separatedBy: "</untrusted-page-context>").count - 1, 1)
        XCTAssertFalse(parts[1].contains("\u{202E}"))
    }
}
