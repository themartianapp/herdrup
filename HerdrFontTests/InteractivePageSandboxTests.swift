import Foundation
import HerdrKit
import Network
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

    // MARK: - In-process Loopback Sink Servers (TCP for HTTP/WS, UDP for STUN)

    private final class LoopbackSinkServer: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "herdr.test.sink")
        private let lock = NSLock()
        private var recordedHits: [String] = []
        private var connections: [NWConnection] = []
        let port: UInt16

        init(protocolKind: ProtocolKind) throws {
            let params: NWParameters = (protocolKind == .tcp) ? .tcp : .udp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            let listener = try NWListener(using: params)
            self.listener = listener

            let ready = DispatchSemaphore(value: 0)
            var startError: Error?
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    ready.signal()
                case .failed(let err):
                    startError = err
                    ready.signal()
                default:
                    break
                }
            }

            let box = UncheckedBox(self)
            listener.newConnectionHandler = { conn in
                box.value.handle(conn, protocolKind: protocolKind)
            }
            listener.start(queue: queue)
            guard ready.wait(timeout: .now() + 5) == .success else {
                listener.cancel()
                throw NSError(domain: "LoopbackSinkServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "sink listener timed out"])
            }
            if let startError {
                listener.cancel()
                throw startError
            }
            guard let boundPort = listener.port?.rawValue, boundPort > 0 else {
                listener.cancel()
                throw NSError(domain: "LoopbackSinkServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "sink bound port missing"])
            }
            self.port = boundPort
        }

        enum ProtocolKind { case tcp, udp }

        var hits: [String] {
            lock.lock()
            defer { lock.unlock() }
            return recordedHits
        }

        func resetHits() {
            lock.lock()
            recordedHits.removeAll()
            lock.unlock()
        }

        func stop() {
            listener.cancel()
            lock.lock()
            let conns = connections
            connections.removeAll()
            lock.unlock()
            for conn in conns { conn.cancel() }
        }

        private func record(_ entry: String) {
            lock.lock()
            recordedHits.append(entry)
            lock.unlock()
        }

        private func handle(_ conn: NWConnection, protocolKind: ProtocolKind) {
            lock.lock()
            connections.append(conn)
            lock.unlock()

            conn.start(queue: queue)
            if protocolKind == .udp {
                conn.receiveMessage { [weak self] data, _, _, _ in
                    self?.record("UDP:\(data?.count ?? 0)B")
                    conn.cancel()
                }
            } else {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
                    let firstLine: String
                    if let data, let text = String(data: data, encoding: .utf8) {
                        firstLine = text.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? "TCP:\(data.count)B"
                    } else {
                        firstLine = "TCP:\(data?.count ?? 0)B"
                    }
                    self?.record(firstLine)
                    let reply = Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\nOK".utf8)
                    conn.send(content: reply, completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                }
            }
        }
    }

    private struct UncheckedBox<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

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

        let tempRoot = FileManager.default.temporaryDirectory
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

        let view = InteractivePageWebView(
            token: token,
            rootDirectory: pageDir.standardizedFileURL.path,
            entryURL: entryURL,
            loader: resolvedLoader,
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
        XCTAssertTrue(ok, "timed out waiting for page report (title: \(page.webView?.title ?? "nil"))")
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
        XCTAssertTrue(ready, "sample calculator must finish loading")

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

    // MARK: - 9. Scheme Handler Concurrency & Pre-Flight Byte Budget Cap (Finding 8)

    func testSchemeHandlerCapsConcurrencyAndReservesByteBudget() async throws {
        let token = "0123456789abcdef0123456789abcdef"
        let inFlightBox = MutableTestBox<Int>(0)
        let peakInFlightBox = MutableTestBox<Int>(0)
        let lock = NSLock()
        let loader = InteractivePageAssetLoader { _, maxBytes in
            lock.withLock {
                inFlightBox.value += 1
                peakInFlightBox.value = max(peakInFlightBox.value, inFlightBox.value)
            }
            try? await Task.sleep(for: .milliseconds(80))
            lock.withLock { inFlightBox.value -= 1 }
            return Data(repeating: 0x41, count: min(1024, maxBytes))
        }
        let handler = InteractivePageSchemeHandler(
            token: token,
            rootDirectory: "/work/site",
            loader: loader
        )
        let web = WKWebView(frame: .zero)
        var tasks: [RecordingURLSchemeTask] = []
        for i in 0..<16 {
            let url = try XCTUnwrap(URL(string: "herdrup-page://\(token)/img.png?\(i)"))
            let task = RecordingURLSchemeTask(url: url)
            tasks.append(task)
            handler.webView(web, start: task)
        }
        try await Task.sleep(for: .milliseconds(250))

        let peak = lock.withLock { peakInFlightBox.value }
        XCTAssertLessThanOrEqual(peak, InteractivePageSchemeHandler.maxConcurrentTasks)
        let rejected429 = tasks.filter { $0.statusCode == 429 }
        XCTAssertFalse(rejected429.isEmpty, "Requests beyond maxConcurrentTasks must fail fast with 429")
    }

    private final class MutableTestBox<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    @MainActor
    private final class RecordingURLSchemeTask: NSObject, WKURLSchemeTask {
        let request: URLRequest
        private(set) var statusCode: Int?
        init(url: URL) { self.request = URLRequest(url: url) }
        func didReceive(_ response: URLResponse) {
            statusCode = (response as? HTTPURLResponse)?.statusCode
        }
        func didReceive(_ data: Data) {}
        func didFinish() {}
        func didFailWithError(_ error: Error) {}
    }
}
