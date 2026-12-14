import XCTest

@testable import HerdrKit

final class WebViewPolicyTests: XCTestCase {

    /// The rule list must be a JSON array of well-formed block rules, then the one
    /// exception for the viewer's own document; a malformed list fails to compile at
    /// runtime and the viewer would silently lose its network protection.
    func testRuleListIsValidJSONArrayOfBlockRules() throws {
        let rules = try ruleList()
        XCTAssertGreaterThan(rules.count, 1, "block rules and the document exception")
        for rule in rules.dropLast() {
            let trigger = try XCTUnwrap(rule["trigger"] as? [String: Any])
            XCTAssertNotNil(trigger["url-filter"] as? String, "each rule needs a url-filter")
            let action = try XCTUnwrap(rule["action"] as? [String: Any])
            XCTAssertEqual(action["type"] as? String, "block", "each rule before the exception must block")
        }
    }

    /// THE EXCEPTION IS ONE LOAD WIDE. The viewer loads the file at `documentBaseURL`
    /// (https, so the page is a secure context and WebGPU exists); the last rule lets
    /// exactly that URL load, and only as a document. Anything wider would let a file
    /// fetch or embed from the network again.
    func testOnlyTheViewersOwnDocumentLoadIsExempt() throws {
        let rules = try ruleList()
        let exemptions = rules.filter { ($0["action"] as? [String: Any])?["type"] as? String != "block" }
        XCTAssertEqual(exemptions.count, 1, "one exception, no more")
        let last = try XCTUnwrap(rules.last)
        let action = try XCTUnwrap(last["action"] as? [String: Any])
        XCTAssertEqual(action["type"] as? String, "ignore-previous-rules",
                       "the exception comes last, so it lifts the block rules above it")
        let trigger = try XCTUnwrap(last["trigger"] as? [String: Any])
        XCTAssertEqual(trigger["resource-type"] as? [String], ["document"],
                       "fetches, images, scripts and the rest stay blocked")
        XCTAssertEqual(trigger["load-context"] as? [String], ["top-frame"],
                       "a frame loading the address stays blocked by the rules too")
        let filter = try XCTUnwrap(trigger["url-filter"] as? String)

        let base = WebViewPolicy.documentBaseURL.absoluteString
        XCTAssertEqual(WebViewPolicy.documentBaseURL.scheme, "https", "a secure context needs https")
        XCTAssertTrue(WebViewPolicy.documentBaseURL.host?.hasSuffix(".invalid") == true,
                      "the address must never resolve (RFC 6761)")
        XCTAssertTrue(Self.filterMatches(filter, base), "the viewer's own load must not be blocked")
        for other in ["https://gram-preview.invalid/x", "https://gram-preview.invalid/?q",
                      "https://gram-previewXinvalid/", "https://evil.example/",
                      "https://evil.example/https://gram-preview.invalid/",
                      "http://gram-preview.invalid/"] {
            XCTAssertFalse(Self.filterMatches(filter, other), "\(other) must stay blocked")
        }
        let filters = try urlFilters()
        XCTAssertTrue(filters.contains { Self.filterMatches($0, base) },
                      "the base URL is blocked as anything other than the document")
    }

    /// SCRIPT IS OFF UNTIL ASKED FOR. A reader who has never opened Settings has no
    /// value stored under the key, and that absence must render an untrusted document
    /// without script — the state the viewer's whole threat model assumes.
    func testJavaScriptIsOffUntilTheSettingIsTurnedOn() throws {
        let suite = "herdr.webviewpolicy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertNil(defaults.object(forKey: WebViewPolicy.javaScriptDefaultsKey),
                     "a fresh install stores nothing under the key")
        XCTAssertFalse(WebViewPolicy.javaScriptEnabled(in: defaults),
                       "an unset preference must render without script")

        defaults.set(true, forKey: WebViewPolicy.javaScriptDefaultsKey)
        XCTAssertTrue(WebViewPolicy.javaScriptEnabled(in: defaults),
                      "and turning it on must reach the viewer")

        defaults.set(false, forKey: WebViewPolicy.javaScriptDefaultsKey)
        XCTAssertFalse(WebViewPolicy.javaScriptEnabled(in: defaults),
                       "turning it back off must stick")
    }

    /// Every network scheme must be matched by some block rule, and the inline
    /// document + inline assets must NOT be — the exact split that keeps a hostile
    /// file from beaconing out while still letting the report render (issue #92: the
    /// old wrapper blocked its own content and painted blank).
    func testBlocksEveryNetworkSchemeAndAllowsInlineContent() throws {
        let filters = try urlFilters()

        let testURLs: [String: String] = [
            "http": "http://host/x", "https": "https://host/x",
            "ws": "ws://host/x", "wss": "wss://host/x",
            "ftp": "ftp://host/x", "ftps": "ftps://host/x",
            "file": "file:///etc/passwd", "blob": "blob:abcdef",
        ]
        for scheme in WebViewPolicy.blockedSchemes {
            let url = try XCTUnwrap(testURLs[scheme], "missing test URL for \(scheme)")
            XCTAssertTrue(
                filters.contains { Self.filterMatches($0, url) },
                "\(scheme) (\(url)) should be blocked")
        }
        for allowed in WebViewPolicy.allowedInlineURLs {
            XCTAssertFalse(
                filters.contains { Self.filterMatches($0, allowed) },
                "\(allowed) must not be blocked or the viewer goes blank")
        }
        // WebKit matches url-filters case-insensitively, so a hostile file cannot dodge
        // the rule by uppercasing the scheme.
        XCTAssertTrue(filters.contains { Self.filterMatches($0, "HTTP://Host/x") },
                      "uppercase http scheme must still be blocked")
        XCTAssertTrue(filters.contains { Self.filterMatches($0, "FILE:///etc/passwd") },
                      "uppercase file scheme must still be blocked")
    }

    /// A frame inside the document may load inline content (an `<iframe srcdoc>`, a blank
    /// frame, a `data:` document) but nothing that leaves the file. `about:blank` keeps a
    /// query and still means blank (HTML's "matches about:blank"); `about:srcdoc` does not.
    func testInlineFramesMayLoadOnlyInlineContent() {
        for allowed in ["about:srcdoc", "about:blank", "ABOUT:SRCDOC", "about:blank#top",
                        "about:blank?mode=preview", "about:blank?mode=preview#top",
                        "data:text/html,hi", "data:image/png;base64,AAAA"] {
            XCTAssertTrue(WebViewPolicy.allowsInlineFrameLoad(URL(string: allowed)),
                          "\(allowed) is inline and must render in a frame")
        }
        for refused in ["https://host/x", "http://host/x", "file:///etc/passwd", "blob:abcdef",
                        "javascript:alert(1)", "about:config", "about:srcdocx", "about:srcdoc?x",
                        "about:blankx", "herdrup://pair"] {
            XCTAssertFalse(WebViewPolicy.allowsInlineFrameLoad(URL(string: refused)),
                           "\(refused) must stay frozen")
        }
        XCTAssertFalse(WebViewPolicy.allowsInlineFrameLoad(nil), "a load with no URL must stay frozen")
    }

    private func ruleList() throws -> [[String: Any]] {
        let data = Data(WebViewPolicy.blockNetworkRuleListJSON.utf8)
        return try XCTUnwrap((try JSONSerialization.jsonObject(with: data)) as? [[String: Any]])
    }

    /// The BLOCK rules' filters (the document exception is checked on its own).
    private func urlFilters() throws -> [String] {
        try ruleList()
            .filter { ($0["action"] as? [String: Any])?["type"] as? String == "block" }
            .compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
    }

    /// A content-blocker url-filter is a regex over the URL that WebKit matches
    /// CASE-INSENSITIVELY by default; NSRegularExpression with `.caseInsensitive`
    /// emulates whether a given URL would match a given filter.
    private static func filterMatches(_ pattern: String, _ url: String) -> Bool {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        else { return false }
        return re.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
    }
}
