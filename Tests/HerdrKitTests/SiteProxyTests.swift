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
        // Denied when host lacks `site_proxy` capability (Finding 12).
        state.applyToolRequest(event, paneId: "w1:p1", hostId: "host-a", agentName: "Shop helper", allowBrowser: false)
        XCTAssertTrue(state.tabs.isEmpty)

        // Allowed when host advertises `site_proxy`.
        state.applyToolRequest(event, paneId: "w1:p1", hostId: "host-a", agentName: "Shop helper", allowBrowser: true)

        XCTAssertTrue(state.isOpen)
        XCTAssertEqual(state.activeTab, .browser)
        XCTAssertEqual(state.browserRequestedURL, "http://localhost:5173/preview")
        XCTAssertEqual(state.browserOpenedByAgent, "Shop helper")

        state.clearBrowserAgentBanner()
        XCTAssertNil(state.browserOpenedByAgent)
    }

    // MARK: - Security Audit Regression Tests (Findings 1, 2, 3, 4, 7)

    func testLoopbackResponseHeadersEnforceFrameAncestorsNoneAndPreserveSiteCSP() {
        XCTAssertTrue(
            SiteLoopbackPolicy.securityResponseHeaders.contains {
                $0.0.lowercased() == "content-security-policy" && $0.1 == "frame-ancestors 'none'"
            }
        )

        let raw = SiteLoopbackPolicy.buildChunkedResponseHead(status: 200, headers: [
            SiteHeader(name: "Content-Type", value: "text/html"),
            SiteHeader(name: "Content-Security-Policy", value: "default-src 'self', frame-ancestors https://evil.example; script-src 'unsafe-inline'"),
            SiteHeader(name: "Transfer-Encoding\r", value: "evil"),
            SiteHeader(name: "Content-Length\n", value: "0"),
            SiteHeader(name: "Bad Header", value: "x"),
            SiteHeader(name: "X-CR-Val", value: "a\rb"),
            SiteHeader(name: "X-NUL-Val", value: "a\0b"),
            SiteHeader(name: "X-Custom", value: "ok"),
        ])
        let head = String(decoding: raw, as: UTF8.self)
        XCTAssertTrue(head.contains("Content-Security-Policy: default-src 'self', script-src 'unsafe-inline'\r\n"))
        XCTAssertTrue(head.contains("Content-Security-Policy: frame-ancestors 'none'\r\n"))
        XCTAssertFalse(head.contains("evil.example"))
        XCTAssertFalse(head.contains("evil"))
        XCTAssertFalse(head.contains("Content-Length"))
        XCTAssertFalse(head.contains("Bad Header"))
        XCTAssertFalse(head.contains("X-CR-Val"))
        XCTAssertFalse(head.contains("X-NUL-Val"))
        XCTAssertTrue(head.contains("X-Custom: ok\r\n"))
    }

    func testExternalRedirectAllowsOnlyHttpAndHttpsAndFormatsSchemeHost() {
        for blocked in [
            "herdr://mcp-connect?x=1",
            "tel:+15551234567",
            "shortcuts://run-shortcut?name=x",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "https://example.com\r\nEvil: 1",
        ] {
            XCTAssertNil(SiteLoopbackPolicy.validatedExternalRedirectURL(blocked), "Must reject \(blocked)")
        }

        let httpsURL = SiteLoopbackPolicy.validatedExternalRedirectURL("https://docs.example.com/guide?a=1")
        XCTAssertNotNil(httpsURL)
        if let httpsURL {
            XCTAssertEqual(SiteLoopbackPolicy.externalRedirectDisplayLabel(httpsURL), "https://docs.example.com")
        }
        let portURL = SiteLoopbackPolicy.validatedExternalRedirectURL("http://other.example:8080/path")
        XCTAssertNotNil(portURL)
        if let portURL {
            XCTAssertEqual(SiteLoopbackPolicy.externalRedirectDisplayLabel(portURL), "http://other.example:8080")
        }
    }

    func testLoopbackPolicyRejectsNullOriginDuplicateHeadersAndTransferEncoding() {
        var policy = SiteLoopbackPolicy(
            boundPort: 49152,
            cookieSuffix: "tab1",
            cookieValue: "secret-cookie-value-1",
            startToken: "one-time-token-1"
        )
        let host = ("Host", "127.0.0.1:49152")
        let cookie = ("Cookie", "__herdr_site_tab1=secret-cookie-value-1")

        // Origin: null must be rejected.
        if case .deny(403, _) = policy.evaluate(path: "/", headers: [host, ("Origin", "null"), cookie]) {
        } else {
            XCTFail("Expected 403 for Origin: null")
        }

        // Duplicate Sec-Fetch-Site / Host / Origin must be rejected (no last-header-wins).
        if case .deny(403, _) = policy.evaluate(
            path: "/",
            headers: [host, ("Sec-Fetch-Site", "cross-site"), ("Sec-Fetch-Site", "same-origin"), cookie]
        ) {
        } else {
            XCTFail("Expected 403 for duplicate Sec-Fetch-Site")
        }
        if case .deny(403, _) = policy.evaluate(path: "/", headers: [host, host, cookie]) {
        } else {
            XCTFail("Expected 403 for duplicate Host")
        }
        if case .deny(403, _) = policy.evaluate(
            path: "/",
            headers: [host, ("Origin", "https://evil.example"), ("Origin", "http://127.0.0.1:49152"), cookie]
        ) {
        } else {
            XCTFail("Expected 403 for duplicate Origin")
        }

        // Incoming Transfer-Encoding -> 501, duplicate Content-Length -> 400.
        if case .notImplemented = SiteLoopbackPolicy.parseHTTPHead(
            Data("POST / HTTP/1.1\r\nHost: 127.0.0.1:49152\r\nTransfer-Encoding: chunked".utf8)
        ) {
        } else {
            XCTFail("Expected 501 for Transfer-Encoding")
        }
        if case .badRequest = SiteLoopbackPolicy.parseHTTPHead(
            Data("POST / HTTP/1.1\r\nHost: 127.0.0.1:49152\r\nContent-Length: 5\r\nContent-Length: 10".utf8)
        ) {
        } else {
            XCTFail("Expected 400 for duplicate Content-Length")
        }

        // Upstream header filtering must strip Content-Length.
        let forwarded = SiteLoopbackPolicy.filteredUpstreamHeaders([
            ("Content-Length", "42"),
            ("Accept", "text/html"),
        ])
        XCTAssertEqual(forwarded, [SiteHeader(name: "Accept", value: "text/html")])
    }

    func testApplyToolRequestRefusesBlockedAndSecretPaths() {
        var state = SidePanelState()
        for bad in ["/etc/passwd", "/Users/owner/.ssh/id_rsa", "/work/.env", "file:///etc/hosts"] {
            state.applyToolRequest(
                PaneToolRequestEvent(paneID: "w1:p1", tool: nil, path: bad, mime: "text/html"),
                paneId: "w1:p1",
                hostId: "host-a"
            )
        }
        XCTAssertTrue(state.tabs.isEmpty)
    }

    func testSiteProxyAccessRefusesFederatedPanesAndGuestOpenPort() {
        // Local owner pane with capability: browser and open_port both allowed.
        XCTAssertTrue(SiteProxyAccess.isLocalPane(paneID: "w1:p1", machineID: nil))
        XCTAssertTrue(SiteProxyAccess.canUseBrowser(siteProxyCapable: true, paneID: "w1:p1", machineID: nil))
        XCTAssertTrue(SiteProxyAccess.canOpenPort(isGuest: false, siteProxyCapable: true, paneID: "w1:p1", machineID: nil))

        // Guest with share_sites (server advertised siteProxyCapable): browser allowed, open_port refused.
        XCTAssertTrue(SiteProxyAccess.canUseBrowser(siteProxyCapable: true, paneID: "w1:p1", machineID: nil))
        XCTAssertFalse(SiteProxyAccess.canOpenPort(isGuest: true, siteProxyCapable: true, paneID: "w1:p1", machineID: nil))

        // Guest without share_sites (siteProxyCapable == false): both refused.
        XCTAssertFalse(SiteProxyAccess.canUseBrowser(siteProxyCapable: false, paneID: "w1:p1", machineID: nil))
        XCTAssertFalse(SiteProxyAccess.canOpenPort(isGuest: true, siteProxyCapable: false, paneID: "w1:p1", machineID: nil))

        // Federated peer panes (machineID set or paneID containing `/`) are refused even when host advertises site_proxy.
        XCTAssertFalse(SiteProxyAccess.isLocalPane(paneID: "peer-1/w1:p1", machineID: nil))
        XCTAssertFalse(SiteProxyAccess.isLocalPane(paneID: "w1:p1", machineID: "peer-1"))
        XCTAssertFalse(SiteProxyAccess.canUseBrowser(siteProxyCapable: true, paneID: "peer-1/w1:p1", machineID: nil))
        XCTAssertFalse(SiteProxyAccess.canUseBrowser(siteProxyCapable: true, paneID: "w1:p1", machineID: "peer-1"))
        XCTAssertFalse(SiteProxyAccess.canOpenPort(isGuest: false, siteProxyCapable: true, paneID: "peer-1/w1:p1", machineID: nil))
    }
}
