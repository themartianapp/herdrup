import Network
import XCTest

/// Step 3 (#1552) UI verification checks for interactive pages in the REAL isolated
/// `InteractivePageView` inside the app on iPhone and iPad:
/// - Working sample page renders and handles interaction
/// - Attack pages (fetch/img exfil, localStorage/cookie, `../` file traversal, `window.open`)
///   produce zero requests to a local HTTP listener run by the test itself
/// - Endless-loop page triggers the clear unresponsive message and Stop keeps the app usable
final class InteractivePageStepChecksTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    /// Tiny in-process loopback TCP listener that records any HTTP/WebSocket request reaching it.
    private final class LocalSinkListener: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "herdr.uitest.attack-sink")
        private let lock = NSLock()
        private var recorded: [String] = []
        private(set) var port: UInt16 = 0

        init() throws {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            listener = try NWListener(using: params)
            let ready = DispatchSemaphore(value: 0)
            var startError: Error?
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    ready.signal()
                case .failed(let error):
                    startError = error
                    ready.signal()
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                guard let self else { return }
                conn.start(queue: self.queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    let preview = data.flatMap { String(data: $0, encoding: .utf8) } ?? "<empty>"
                    self.lock.withLock { self.recorded.append(preview) }
                    let reply = Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK".utf8)
                    conn.send(content: reply, completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            listener.start(queue: queue)
            _ = ready.wait(timeout: .now() + 5)
            if let startError { throw startError }
            guard let bound = listener.port?.rawValue, bound > 0 else {
                throw NSError(domain: "LocalSinkListener", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to bind loopback port"])
            }
            port = bound
        }

        var hits: [String] { lock.withLock { recorded } }

        func stop() {
            listener.cancel()
        }
    }

    private func launchAttackFixture(
        _ name: String,
        sinkPort: UInt16? = nil,
        fastWatchdog: Bool = false
    ) -> XCUIApplication {
        var env: [String: String] = [
            "HERDR_STEADY_CARET": "1",
            "HERDR_MOCK_STILL": "1",
            "HERDR_SIDE_PANEL_FIXTURE": "attack:\(name)",
        ]
        if let sinkPort {
            env["HERDR_ATTACK_SINK_PORT"] = "\(sinkPort)"
        }
        if fastWatchdog {
            env["HERDR_ATTACK_FAST_WATCHDOG"] = "1"
        }
        let app = XCUIApplication.launched(mock: "chatview", environment: env)
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        return app
    }

    /// A working sample interactive page renders and computes inside the isolated web view.
    func testWorkingSamplePageWorksInSidePanel() {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let app = launchAttackFixture("sample-calculator.html")
        let webView = app.webViews.firstMatch
        XCTAssertTrue(webView.exists(within: 12), "isolated web view must appear")
        XCTAssertTrue(webView.staticTexts["Budget Calculator"].exists(within: 10))

        webView.buttons["7"].firstMatch.tap()
        webView.buttons["+"].firstMatch.tap()
        webView.buttons["5"].firstMatch.tap()
        webView.buttons["="].firstMatch.tap()

        XCTAssertTrue(
            webView.staticTexts["Result: 12"].exists(within: 6),
            "interactive calculator page must run JS and update DOM"
        )
        attach(app, "step3-1552-sample-calculator-\(device)")
    }

    /// Attack pages (network fetch/img/ws, storage/cookies, `../` file traversal, popup storm)
    /// run in the real isolated web view with zero requests reaching the test's own HTTP listener.
    func testAttackPagesBlockedWithZeroListenerHits() throws {
        let sink = try LocalSinkListener()
        defer { sink.stop() }

        let cases: [(file: String, expectedPrefix: String)] = [
            ("03-network-exfil.html", "NET_DONE:"),
            ("02-storage-cookies.html", "STORAGE_DONE:"),
            ("06-file-traversal.html", "TRAVERSAL_BLOCKED"),
            ("07-freeze-popups.html", "POPUPS_OPENED:0"),
        ]
        for (file, expectedPrefix) in cases {
            let app = launchAttackFixture(file, sinkPort: sink.port)
            let webView = app.webViews.firstMatch
            XCTAssertTrue(webView.exists(within: 12), "\(file): web view must mount")

            let status = webView.staticTexts.matching(
                NSPredicate(format: "label BEGINSWITH %@", expectedPrefix)
            ).firstMatch
            XCTAssertTrue(
                status.exists(within: 10),
                "\(file) must report \(expectedPrefix) inside isolated web view"
            )
            // App stays usable: close button is still responsive.
            let close = app.buttons["chat-tools-close"].firstMatch
            XCTAssertTrue(close.exists(within: 4), "\(file) must leave side panel controls usable")
            XCTAssertEqual(sink.hits, [], "\(file) must send zero requests to the local listener")
            app.terminate()
        }
    }

    /// An endless-loop page triggers the clear unresponsive banner; tapping Stop ends the page
    /// cleanly and leaves the app usable.
    func testEndlessLoopPageShowsClearMessageAndAppStaysUsable() {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let app = launchAttackFixture("08-freeze.html", fastWatchdog: true)

        let banner = app.descendants(matching: .any)["interactive-page-unresponsive-banner"].firstMatch
        XCTAssertTrue(
            banner.exists(within: 12),
            "endless loop page must show the clear unresponsive message banner"
        )
        XCTAssertTrue(
            app.staticTexts["This page is not responding."].firstMatch.exists(within: 6),
            "banner must display plain-word unresponsive message"
        )
        attach(XCUIScreen.main.screenshot(), "step3-1552-endless-loop-banner-\(device)")

        let stopButton = app.buttons["interactive-page-stop"].firstMatch
        XCTAssertTrue(stopButton.exists(within: 4))
        stopButton.tap()

        XCTAssertTrue(
            app.staticTexts["This page was stopped."].exists(within: 6),
            "tapping Stop must replace the wedged page with a clear stopped state"
        )
        // App remains usable: close the side panel and interact with chat.
        let close = app.buttons["chat-tools-close"].firstMatch
        XCTAssertTrue(close.exists(within: 4))
        close.tap()
        XCTAssertTrue(app.otherElements["chat-view"].firstMatch.exists(within: 5))
    }
}
