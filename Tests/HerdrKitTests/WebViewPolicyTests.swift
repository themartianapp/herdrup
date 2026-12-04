import XCTest

@testable import HerdrKit

final class WebViewPolicyTests: XCTestCase {

    /// The rule list must be a JSON array of well-formed block rules; a malformed
    /// list fails to compile at runtime and the viewer would silently lose its
    /// network protection.
    func testRuleListIsValidJSONArrayOfBlockRules() throws {
        let data = Data(WebViewPolicy.blockNetworkRuleListJSON.utf8)
        let obj = try JSONSerialization.jsonObject(with: data)
        let rules = try XCTUnwrap(obj as? [[String: Any]])
        XCTAssertFalse(rules.isEmpty, "rule list must not be empty")
        for rule in rules {
            let trigger = try XCTUnwrap(rule["trigger"] as? [String: Any])
            XCTAssertNotNil(trigger["url-filter"] as? String, "each rule needs a url-filter")
            let action = try XCTUnwrap(rule["action"] as? [String: Any])
            XCTAssertEqual(action["type"] as? String, "block", "each rule must block")
        }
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

    private func urlFilters() throws -> [String] {
        let data = Data(WebViewPolicy.blockNetworkRuleListJSON.utf8)
        let rules = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: data)) as? [[String: Any]])
        return rules.compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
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
