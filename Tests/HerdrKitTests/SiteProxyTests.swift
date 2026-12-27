import Foundation
import XCTest
@testable import HerdrKit

final class SiteProxyTests: XCTestCase {

    // MARK: - Capabilities & Wire Decoding

    func testServerCapabilitiesSiteProxyDefaultsFalseAndDecodesTrue() throws {
        let empty = try JSONDecoder().decode(ServerCapabilities.self, from: Data("{}".utf8))
        XCTAssertFalse(empty.siteProxy)

        let enabled = try JSONDecoder().decode(
            ServerCapabilities.self,
            from: Data(#"{"site_proxy":true}"#.utf8)
        )
        XCTAssertTrue(enabled.siteProxy)
    }

    func testSiteInfoDecodesAllFieldsAndUnknownSourceFallback() throws {
        let json = """
        {
          "sites": [
            {
              "id": "site_abc123",
              "pane_id": "w1:p1",
              "port": 5173,
              "scheme": "http",
              "host_label": "localhost:5173",
              "pid": 4242,
              "process": "node",
              "started_unix_ms": 1735320000000,
              "source": "process_tree"
            },
            {
              "id": "site_future",
              "pane_id": "w1:p1",
              "port": 8080,
              "scheme": "http",
              "host_label": "localhost:8080",
              "source": "future_discovery_mode"
            }
          ],
          "revision": 4
        }
        """
        let list = try JSONDecoder().decode(SiteListResult.self, from: Data(json.utf8))
        XCTAssertEqual(list.revision, 4)
        XCTAssertEqual(list.sites.count, 2)
        XCTAssertEqual(list.sites[0].id, "site_abc123")
        XCTAssertEqual(list.sites[0].port, 5173)
        XCTAssertEqual(list.sites[0].pid, 4242)
        XCTAssertEqual(list.sites[0].process, "node")
        XCTAssertEqual(list.sites[0].source, .processTree)
        XCTAssertEqual(list.sites[1].source, .unknown)
    }

    func testSiteHTTPStreamEventDecodesOpenedChunkEndAndError() throws {
        let opened = try SiteHTTPStreamEvent.decode(
            #"{"id":"4","result":{"type":"site_http_stream_opened","status":200,"headers":[{"name":"content-type","value":"text/event-stream"}],"external_redirect":null}}"#
        )
        XCTAssertEqual(
            opened,
            .opened(status: 200, headers: [SiteHeader(name: "content-type", value: "text/event-stream")], externalRedirect: nil)
        )

        let chunk = try SiteHTTPStreamEvent.decode(#"{"type":"chunk","data_base64":"SGVsbG8="}"#)
        XCTAssertEqual(chunk, .chunk(Data("Hello".utf8)))

        let end = try SiteHTTPStreamEvent.decode(#"{"type":"end","bytes_sent":5,"truncated":false}"#)
        XCTAssertEqual(end, .end(bytesSent: 5, truncated: false))

        let err = try SiteHTTPStreamEvent.decode(#"{"type":"error","error":{"code":"site_closed","message":"site closed"}}"#)
        XCTAssertEqual(err, .error(code: "site_closed", message: "site closed"))
    }

    func testSiteWSFrameRoundTripsTextBinaryCloseAndError() throws {
        let textLine = try SiteWSFrame.text("{\"type\":\"update\"}").encodeLine()
        XCTAssertEqual(SiteWSFrame.decodeLine(textLine), .text("{\"type\":\"update\"}"))

        let binData = Data([0x01, 0x02, 0xFF])
        let binLine = try SiteWSFrame.binary(binData).encodeLine()
        XCTAssertEqual(SiteWSFrame.decodeLine(binLine), .binary(binData))

        let closeLine = try SiteWSFrame.close(code: 1000, reason: "normal").encodeLine()
        XCTAssertEqual(SiteWSFrame.decodeLine(closeLine), .close(code: 1000, reason: "normal"))

        let errLine = #"{"op":"error","error":{"code":"guest_revoked","message":"guest access revoked"}}"#
        XCTAssertEqual(SiteWSFrame.decodeLine(errLine), .error(code: "guest_revoked", message: "guest access revoked"))
    }

    func testSiteListChangedEventDecodes() throws {
        let started = try SiteListStreamLine.decode(#"{"id":"1","result":{"type":"subscription_started"}}"#)
        XCTAssertEqual(started, .started)

        let changed = try SiteListStreamLine.decode(
            #"{"event":"site.list_changed","data":{"type":"site_list_changed","pane_id":"w1:p1","revision":5}}"#
        )
        XCTAssertEqual(changed, .listChanged(SiteListChangedEvent(paneID: "w1:p1", revision: 5)))
    }

    // MARK: - Address Bar Parser

    func testAddressParserHandlesLocalPortsPublicURLsAndRejectsDangerousSchemes() {
        XCTAssertEqual(SiteAddressParser.parse("localhost:5173"), .localPort(port: 5173, path: "/"))
        XCTAssertEqual(SiteAddressParser.parse("http://localhost:8080/api?x=1"), .localPort(port: 8080, path: "/api?x=1"))
        XCTAssertEqual(SiteAddressParser.parse("127.0.0.1:3000/app"), .localPort(port: 3000, path: "/app"))
        XCTAssertEqual(SiteAddressParser.parse("[::1]:4000"), .localPort(port: 4000, path: "/"))

        if case .publicURL(let url) = SiteAddressParser.parse("example.com/docs") {
            XCTAssertEqual(url.absoluteString, "https://example.com/docs")
        } else {
            XCTFail("Expected public URL for example.com/docs")
        }

        for bad in [
            "",
            "   ",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "blob:https://example.com/123",
            "ftp://example.com/file",
            "localhost",
            "http://example.com\r\nEvil: 1",
        ] {
            if case .rejected = SiteAddressParser.parse(bad) {
                // expected
            } else {
                XCTFail("Expected rejection for \(bad)")
            }
        }
    }

    // MARK: - Loopback Security Policy (`SPEC-step3-4` §9.11)

    func testLoopbackPolicyEnforcesHostOriginSecFetchSiteAndOneTimeCookie() {
        var policy = SiteLoopbackPolicy(
            boundPort: 49152,
            cookieSuffix: "tab1",
            cookieValue: "secret-cookie-value-1",
            startToken: "one-time-token-1"
        )
        let host = ("Host", "127.0.0.1:49152")

        // 1. Foreign Host (including `*.localhost`!) is rejected.
        for badHost in ["evil.example:49152", "abc.localhost:49152", "127.0.0.1:9999", "localhost:49152"] {
            let res = policy.evaluate(path: "/", headers: [("Host", badHost)])
            guard case .deny(let status, _) = res else {
                return XCTFail("Expected deny for Host \(badHost)")
            }
            XCTAssertEqual(status, 403)
        }

        // 2. `Sec-Fetch-Site: cross-site` is rejected even with valid Host + Cookie.
        let crossSite = policy.evaluate(
            path: "/",
            headers: [host, ("Sec-Fetch-Site", "cross-site"), ("Cookie", "__herdr_site_tab1=secret-cookie-value-1")]
        )
        guard case .deny(403, _) = crossSite else {
            return XCTFail("Expected 403 for Sec-Fetch-Site: cross-site")
        }

        // 3. Foreign `Origin` is rejected.
        let foreignOrigin = policy.evaluate(
            path: "/",
            headers: [host, ("Origin", "https://evil.example"), ("Cookie", "__herdr_site_tab1=secret-cookie-value-1")]
        )
        guard case .deny(403, _) = foreignOrigin else {
            return XCTFail("Expected 403 for foreign Origin")
        }

        // 4. Normal request without cookie is rejected.
        guard case .deny(403, _) = policy.evaluate(path: "/", headers: [host]) else {
            return XCTFail("Expected 403 when cookie is absent")
        }

        // 5. One-time start URL issues `HttpOnly; SameSite=Strict` cookie and redirects to next path.
        let startDecision = policy.evaluate(path: "/__herdr_start/one-time-token-1?next=/shop", headers: [host])
        guard case .issueCookieAndRedirect(let setCookie, let location) = startDecision else {
            return XCTFail("Expected cookie issue + redirect for valid one-time start token")
        }
        XCTAssertTrue(setCookie.contains("__herdr_site_tab1=secret-cookie-value-1"))
        XCTAssertTrue(setCookie.contains("HttpOnly"))
        XCTAssertTrue(setCookie.contains("SameSite=Strict"))
        XCTAssertEqual(location, "/shop")

        // 6. Replaying the one-time start token MUST fail.
        guard case .deny(403, _) = policy.evaluate(path: "/__herdr_start/one-time-token-1", headers: [host]) else {
            return XCTFail("Expected 403 on replayed start token")
        }

        // 7. Authenticated request with exact cookie and same-origin passes.
        let allowed = policy.evaluate(
            path: "/shop",
            headers: [
                host,
                ("Origin", "http://127.0.0.1:49152"),
                ("Sec-Fetch-Site", "same-origin"),
                ("Cookie", "__herdr_site_tab1=secret-cookie-value-1"),
            ]
        )
        XCTAssertEqual(allowed, .allow)

        // 8. Two tabs get distinct cookie names and tokens by default.
        let tabA = SiteLoopbackPolicy(boundPort: 49153)
        let tabB = SiteLoopbackPolicy(boundPort: 49154)
        XCTAssertNotEqual(tabA.cookieName, tabB.cookieName)
        XCTAssertNotEqual(tabA.cookieValue, tabB.cookieValue)
        XCTAssertNotEqual(tabA.startToken, tabB.startToken)
    }

    // MARK: - SidePanelState Browser Integration

    func testApplyToolRequestBrowserOpensTabWithVisibleAgentAttribution() {
        var state = SidePanelState()
        let event = PaneToolRequestEvent(
            paneID: "w1:p1",
            tool: "browser",
            url: "http://localhost:5173/preview"
        )
        state.applyToolRequest(event, paneId: "w1:p1", hostId: "host-a", agentName: "Shop helper")

        XCTAssertTrue(state.isOpen)
        XCTAssertEqual(state.activeTab, .browser)
        XCTAssertEqual(state.browserRequestedURL, "http://localhost:5173/preview")
        XCTAssertEqual(state.browserOpenedByAgent, "Shop helper")

        state.clearBrowserAgentBanner()
        XCTAssertNil(state.browserOpenedByAgent)
    }
}
