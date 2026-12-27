import XCTest

@testable import HerdrKit

final class InteractivePagePolicyTests: XCTestCase {

    func testTokenGenerationAndValidation() {
        let a = InteractivePageToken.generate()
        let b = InteractivePageToken.generate()
        XCTAssertEqual(a.count, InteractivePageToken.hexLength)
        XCTAssertTrue(InteractivePageToken.isValid(a))
        XCTAssertTrue(InteractivePageToken.isValid(b))
        XCTAssertNotEqual(a, b, "128-bit tokens must be unique")

        for invalid in [
            "",
            "abc",
            String(repeating: "a", count: 31),
            String(repeating: "a", count: 33),
            String(repeating: "A", count: 32), // uppercase rejected
            String(repeating: "g", count: 32), // non-hex rejected
            "0123456789abcdef0123456789abcde.", // regex metachar rejected
            "0123456789abcdef0123456789abcde/",
        ] {
            XCTAssertFalse(InteractivePageToken.isValid(invalid), "must reject \(invalid)")
            XCTAssertNil(WebViewPolicy.interactivePageRuleListJSON(token: invalid))
            XCTAssertNil(WebViewPolicy.interactivePageCSP(token: invalid))
            XCTAssertNil(InteractivePagePolicy.origin(token: invalid))
        }
    }

    func testPerTokenContentRuleListBlocksNetworkAndOtherTokens() throws {
        let token = "0123456789abcdef0123456789abcdef"
        let other = "fedcba9876543210fedcba9876543210"
        let json = try XCTUnwrap(WebViewPolicy.interactivePageRuleListJSON(token: token))
        let rules = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]]
        )

        XCTAssertGreaterThan(rules.count, 2)
        for rule in rules.dropLast() {
            let action = try XCTUnwrap(rule["action"] as? [String: Any])
            XCTAssertEqual(action["type"] as? String, "block")
        }
        let last = try XCTUnwrap(rules.last)
        XCTAssertEqual((last["action"] as? [String: Any])?["type"] as? String, "ignore-previous-rules")
        let allowFilter = try XCTUnwrap((last["trigger"] as? [String: Any])?["url-filter"] as? String)

        let blockFilters = rules.dropLast().compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
        for blocked in [
            "http://127.0.0.1:8080/exfil",
            "https://evil.example/leak",
            "ws://127.0.0.1:8080/ws",
            "wss://evil.example/ws",
            "ftp://evil.example/a",
            "ftps://evil.example/a",
            "file:///etc/passwd",
            "herdrup-page://\(other)/index.html",
        ] {
            XCTAssertTrue(blockFilters.contains { Self.matches($0, blocked) }, "\(blocked) must be blocked")
            XCTAssertFalse(Self.matches(allowFilter, blocked), "\(blocked) must not match token exemption")
        }

        XCTAssertTrue(Self.matches(allowFilter, "herdrup-page://\(token)/index.html"))
        XCTAssertTrue(Self.matches(allowFilter, "herdrup-page://\(token)/assets/app.js"))
        XCTAssertFalse(Self.matches(allowFilter, "herdrup-page://\(token)extra/index.html"))

        // Inline data: and blob: remain allowed by the content rules for CSP-permitted assets.
        for allowed in ["data:image/png;base64,AAAA", "blob:herdrup-page://\(token)/1234", "about:blank"] {
            XCTAssertFalse(blockFilters.contains { Self.matches($0, allowed) }, "\(allowed) must not be blocked")
        }
    }

    func testSecurityHeadersIncludeAllRequiredDirectives() throws {
        let token = "0123456789abcdef0123456789abcdef"
        let headers = try XCTUnwrap(
            WebViewPolicy.interactivePageHeaders(token: token, mimeType: "text/html", contentLength: 42)
        )
        XCTAssertEqual(headers["Content-Type"], "text/html; charset=utf-8")
        XCTAssertEqual(headers["Content-Length"], "42")
        XCTAssertEqual(headers["X-Content-Type-Options"], "nosniff")
        XCTAssertEqual(headers["Referrer-Policy"], "no-referrer")
        XCTAssertEqual(headers["X-DNS-Prefetch-Control"], "off")
        XCTAssertEqual(headers["Cross-Origin-Resource-Policy"], "same-origin")
        XCTAssertEqual(headers["Cache-Control"], "no-store")

        let perms = try XCTUnwrap(headers["Permissions-Policy"])
        for feature in ["camera=()", "microphone=()", "geolocation=()", "display-capture=()",
                        "usb=()", "serial=()", "bluetooth=()", "payment=()"] {
            XCTAssertTrue(perms.contains(feature), "Permissions-Policy missing \(feature)")
        }

        let csp = try XCTUnwrap(headers["Content-Security-Policy"])
        for directive in [
            "default-src 'none'",
            "script-src herdrup-page://\(token) 'unsafe-inline' blob:",
            "style-src herdrup-page://\(token) 'unsafe-inline'",
            "img-src herdrup-page://\(token) data: blob:",
            "font-src herdrup-page://\(token) data:",
            "media-src herdrup-page://\(token) data: blob:",
            "connect-src 'none'",
            "frame-src 'none'",
            "worker-src 'none'",
            "object-src 'none'",
            "base-uri 'none'",
            "form-action 'none'",
            "webrtc 'block'",
        ] {
            XCTAssertTrue(csp.contains(directive), "CSP missing \(directive)")
        }
    }

    func testHardeningScriptGuardsWebRTCAndChildFrames() {
        let script = WebViewPolicy.interactivePageHardeningScript
        for needle in [
            "RTCPeerConnection",
            "webkitRTCPeerConnection",
            "mozRTCPeerConnection",
            "RTCDataChannel",
            "contentWindow",
            "contentDocument",
            "frames",
            "sendBeacon",
            "open",
        ] {
            XCTAssertTrue(script.contains(needle), "hardening script must guard \(needle)")
        }
    }

    func testAssetResolutionAllowsWebTypesInsideRootAndRefusesEscapes() throws {
        let token = "0123456789abcdef0123456789abcdef"
        let other = "fedcba9876543210fedcba9876543210"
        let root = "/work/demo/report"

        let validCases: [(String, String)] = [
            ("index.html", "text/html"),
            ("styles/main.css", "text/css"),
            ("js/app.mjs", "application/javascript"),
            ("data/table.csv", "text/csv"),
            ("notes/readme.md", "text/markdown"),
            ("img/badge.svg", "image/svg+xml"),
            ("img/chart.png", "image/png"),
            ("fonts/ui.woff2", "font/woff2"),
            ("media/clip.mp3", "audio/mpeg"),
            ("media/clip.mp4", "video/mp4"),
            ("engine.wasm", "application/wasm"),
        ]
        for (rel, expectedMime) in validCases {
            let url = try XCTUnwrap(InteractivePagePolicy.pageURL(token: token, relativePath: rel))
            let req = try InteractivePagePolicy.resolveAsset(url: url, expectedToken: token, rootDirectory: root)
            XCTAssertEqual(req.relativePath, rel)
            XCTAssertEqual(req.resolvedPath, "\(root)/\(rel)")
            XCTAssertEqual(req.mimeType, expectedMime)
        }

        let refusedURLs: [(String, InteractivePageError)] = [
            ("https://evil.example/index.html", .invalidScheme),
            ("file:///etc/passwd", .invalidScheme),
            ("herdrup-page://\(other)/index.html", .tokenMismatch),
            ("herdrup-page://\(token)/../secret.txt", .pathTraversal),
            ("herdrup-page://\(token)/%2e%2e/secret.txt", .pathTraversal),
            ("herdrup-page://\(token)/sub/%2f/index.html", .pathTraversal),
            ("herdrup-page://\(token)/sub/%5c/index.html", .pathTraversal),
            ("herdrup-page://\(token)/index.html%00.png", .pathTraversal),
            ("herdrup-page://\(token)/.env", .hiddenFileNotAllowed),
            ("herdrup-page://\(token)/.git/config", .hiddenFileNotAllowed),
            ("herdrup-page://\(token)/sub/.hidden.js", .hiddenFileNotAllowed),
            ("herdrup-page://\(token)/id_rsa", .secretFileNotAllowed),
            ("herdrup-page://\(token)/credentials.json", .secretFileNotAllowed),
            ("herdrup-page://\(token)/server.key", .secretFileNotAllowed),
            ("herdrup-page://\(token)/script.py", .unsupportedAssetType),
            ("herdrup-page://\(token)/dump.sqlite", .unsupportedAssetType),
        ]
        for (raw, expected) in refusedURLs {
            let url = try XCTUnwrap(URL(string: raw), "test URL \(raw)")
            XCTAssertThrowsError(
                try InteractivePagePolicy.resolveAsset(url: url, expectedToken: token, rootDirectory: root),
                "must refuse \(raw)"
            ) { error in
                XCTAssertEqual(error as? InteractivePageError, expected, "wrong error for \(raw)")
            }
        }

        // Blocked root directories (and everything below them) plus dot-folders must always be refused.
        let indexURL = try XCTUnwrap(InteractivePagePolicy.pageURL(token: token, relativePath: "index.html"))
        for badRoot in ["/", "/etc", "/etc/nginx", "/var", "/var/log", "/private/var/tmp", "/work/../etc", "/Users/owner/.ssh", "proj/.git"] {
            XCTAssertThrowsError(
                try InteractivePagePolicy.resolveAsset(url: indexURL, expectedToken: token, rootDirectory: badRoot),
                "must refuse root \(badRoot)"
            ) { error in
                XCTAssertEqual(error as? InteractivePageError, .invalidRootDirectory)
            }
        }
        for badEntry in ["/etc/nginx/page.html", "/var/log/page.html", "/Users/owner/.ssh/page.html", "proj/.git/page.html"] {
            XCTAssertNil(InteractivePagePolicy.splitEntryPath(badEntry), "splitEntryPath must refuse \(badEntry)")
        }
    }

    func testWorkingFolderAllowsAncestorDotFoldersAndSystemRoots() throws {
        let token = "0123456789abcdef0123456789abcdef"
        let indexURL = try XCTUnwrap(InteractivePagePolicy.pageURL(token: token, relativePath: "index.html"))

        // Dot folder in an ancestor of the agent's working folder (e.g. .cache/worktrees).
        let worktreeCwd = "/home/x/.cache/worktrees/app"
        let worktreeEntry = try XCTUnwrap(
            InteractivePagePolicy.splitEntryPath("/home/x/.cache/worktrees/app/index.html", agentWorkingDirectory: worktreeCwd)
        )
        XCTAssertEqual(worktreeEntry.rootDirectory, "/home/x/.cache/worktrees/app")
        XCTAssertEqual(worktreeEntry.entryName, "index.html")
        let worktreeAsset = try InteractivePagePolicy.resolveAsset(
            url: indexURL,
            expectedToken: token,
            rootDirectory: worktreeEntry.rootDirectory,
            agentWorkingDirectory: worktreeCwd
        )
        XCTAssertEqual(worktreeAsset.resolvedPath, "/home/x/.cache/worktrees/app/index.html")

        // Subfolder inside the working folder, with uncleaned slashes on cwd.
        let nestedEntry = try XCTUnwrap(
            InteractivePagePolicy.splitEntryPath(
                "/home/x/.cache/worktrees/app/dist/index.html",
                agentWorkingDirectory: "//home/x/.cache/worktrees/app/"
            )
        )
        XCTAssertEqual(nestedEntry.rootDirectory, "/home/x/.cache/worktrees/app/dist")
        _ = try InteractivePagePolicy.resolveAsset(
            url: indexURL,
            expectedToken: token,
            rootDirectory: nestedEntry.rootDirectory,
            agentWorkingDirectory: worktreeCwd
        )

        // System folder list does not apply inside the agent's working folder (/var/www/shop).
        let shopCwd = "/var/www/shop"
        let shopEntry = try XCTUnwrap(
            InteractivePagePolicy.splitEntryPath("/var/www/shop/preview/index.html", agentWorkingDirectory: shopCwd)
        )
        XCTAssertEqual(shopEntry.rootDirectory, "/var/www/shop/preview")
        _ = try InteractivePagePolicy.resolveAsset(
            url: indexURL,
            expectedToken: token,
            rootDirectory: shopEntry.rootDirectory,
            agentWorkingDirectory: shopCwd
        )

        // Dot folders BELOW the working folder are still refused.
        for belowDot in [
            "/home/x/.cache/worktrees/app/.hidden/index.html",
            "/home/x/.cache/worktrees/app/.git/index.html",
            "/home/x/.cache/worktrees/app/dist/.cache/index.html",
        ] {
            XCTAssertNil(
                InteractivePagePolicy.splitEntryPath(belowDot, agentWorkingDirectory: worktreeCwd),
                "dot folder below cwd must be refused: \(belowDot)"
            )
        }
        XCTAssertThrowsError(
            try InteractivePagePolicy.resolveAsset(
                url: indexURL,
                expectedToken: token,
                rootDirectory: "/home/x/.cache/worktrees/app/.hidden",
                agentWorkingDirectory: worktreeCwd
            )
        ) { error in
            XCTAssertEqual(error as? InteractivePageError, .invalidRootDirectory)
        }

        // Whole path segment comparison: sibling with matching string prefix gets no exception.
        XCTAssertNil(
            InteractivePagePolicy.splitEntryPath(
                "/home/x/.cache/worktrees/app-other/index.html",
                agentWorkingDirectory: worktreeCwd
            )
        )
        XCTAssertNil(
            InteractivePagePolicy.splitEntryPath(
                "/var/www/shop2/index.html",
                agentWorkingDirectory: shopCwd
            )
        )

        // Outside the working folder (or without cwd), dot folders and system folders stay refused.
        XCTAssertNil(InteractivePagePolicy.splitEntryPath("/home/x/.cache/worktrees/app/index.html", agentWorkingDirectory: nil))
        XCTAssertNil(InteractivePagePolicy.splitEntryPath("/var/www/shop/index.html", agentWorkingDirectory: nil))
        XCTAssertNil(InteractivePagePolicy.splitEntryPath("/var/log/page.html", agentWorkingDirectory: shopCwd))
    }

    func testTempFoldersAllowedOutsideWorkingFolderButDotFoldersStillRefused() throws {
        let token = "0123456789abcdef0123456789abcdef"
        let indexURL = try XCTUnwrap(InteractivePagePolicy.pageURL(token: token, relativePath: "index.html"))

        let allowedTemps: [(entry: String, expectedRoot: String)] = [
            ("/tmp/index.html", "/tmp"),
            ("/tmp/demo/index.html", "/tmp/demo"),
            ("/private/tmp/demo/index.html", "/private/tmp/demo"),
            ("/var/folders/ab/cd/T/demo/index.html", "/var/folders/ab/cd/T/demo"),
            ("/private/var/folders/ab/cd/T/demo/index.html", "/private/var/folders/ab/cd/T/demo"),
            ("C:/Users/alice/AppData/Local/Temp/demo/index.html", "C:/Users/alice/AppData/Local/Temp/demo"),
            ("C:\\Users\\alice\\AppData\\Local\\Temp\\demo\\index.html", "C:/Users/alice/AppData/Local/Temp/demo"),
            ("C:/Windows/Temp/demo/index.html", "C:/Windows/Temp/demo"),
        ]
        for (entry, expectedRoot) in allowedTemps {
            let split = try XCTUnwrap(
                InteractivePagePolicy.splitEntryPath(entry, agentWorkingDirectory: "/home/x/other"),
                "temp folder must be allowed: \(entry)"
            )
            XCTAssertEqual(split.rootDirectory, expectedRoot)
            XCTAssertEqual(split.entryName, "index.html")
            let req = try InteractivePagePolicy.resolveAsset(
                url: indexURL,
                expectedToken: token,
                rootDirectory: split.rootDirectory,
                agentWorkingDirectory: nil
            )
            XCTAssertEqual(req.resolvedPath, "\(expectedRoot)/index.html")
        }

        // Dot folders inside temp folders and non-temp system folders stay refused.
        for refused in [
            "/tmp/.hidden/index.html",
            "/var/folders/ab/cd/T/.git/index.html",
            "C:/Users/alice/AppData/Local/Temp/.secret/index.html",
            "C:/Windows/System32/index.html",
            "C:/index.html",
        ] {
            XCTAssertNil(
                InteractivePagePolicy.splitEntryPath(refused, agentWorkingDirectory: nil),
                "must refuse \(refused)"
            )
        }
    }

    func testRootHomeAndSecretWorkingFoldersGiveNoException() throws {
        let token = "0123456789abcdef0123456789abcdef"
        let indexURL = try XCTUnwrap(InteractivePagePolicy.pageURL(token: token, relativePath: "index.html"))

        // '/' and Windows drive root give no exception.
        XCTAssertNil(InteractivePagePolicy.splitEntryPath("/var/www/shop/index.html", agentWorkingDirectory: "/"))
        XCTAssertNil(InteractivePagePolicy.splitEntryPath("C:/Windows/System32/index.html", agentWorkingDirectory: "C:/"))

        // Home folder roots give no exception.
        let homeRoots: [(cwd: String, page: String)] = [
            ("/root", "/root/.cache/app/index.html"),
            ("/home/x", "/home/x/.cache/worktrees/app/index.html"),
            ("/Users/alice", "/Users/alice/.cache/app/index.html"),
            ("/var/root", "/var/root/page/index.html"),
            ("C:/Users/alice", "C:/Users/alice/.cache/app/index.html"),
        ]
        for (cwd, page) in homeRoots {
            XCTAssertNil(
                InteractivePagePolicy.splitEntryPath(page, agentWorkingDirectory: cwd),
                "home root \(cwd) must not grant exception for \(page)"
            )
        }

        // Every secret folder gives no exception (exact or nested).
        for secret in [".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".config"] {
            let exactCwd = "/home/x/\(secret)"
            let nestedCwd = "/home/x/\(secret)/sub"
            XCTAssertNil(
                InteractivePagePolicy.splitEntryPath("\(exactCwd)/index.html", agentWorkingDirectory: exactCwd),
                "secret cwd \(exactCwd) must not grant exception"
            )
            XCTAssertNil(
                InteractivePagePolicy.splitEntryPath("\(nestedCwd)/index.html", agentWorkingDirectory: nestedCwd),
                "nested secret cwd \(nestedCwd) must not grant exception"
            )
            XCTAssertThrowsError(
                try InteractivePagePolicy.resolveAsset(
                    url: indexURL,
                    expectedToken: token,
                    rootDirectory: exactCwd,
                    agentWorkingDirectory: exactCwd
                )
            ) { error in
                XCTAssertEqual(error as? InteractivePageError, .invalidRootDirectory)
            }
        }
    }

    func testSecretFilesAndDotFilesRefusedEverywhere() throws {
        let token = "0123456789abcdef0123456789abcdef"
        let cwd = "/home/x/.cache/worktrees/app"

        for badFile in [
            ".env", ".hidden.html", "id_rsa", "credentials", "credentials.json", "credentials.txt",
            "secrets.txt", "server.key", "auth.json", "cookies.json", "cookies.txt",
            "token.json", "api_key.json", "service-account.json", "application_default_credentials.json",
        ] {
            XCTAssertNil(
                InteractivePagePolicy.splitEntryPath("\(cwd)/\(badFile)", agentWorkingDirectory: cwd),
                "must refuse \(badFile) inside eligible cwd"
            )
            XCTAssertNil(
                InteractivePagePolicy.splitEntryPath("/tmp/demo/\(badFile)", agentWorkingDirectory: nil),
                "must refuse \(badFile) inside temp folder"
            )
            let rawURL = try XCTUnwrap(URL(string: "herdrup-page://\(token)/\(badFile)"))
            XCTAssertThrowsError(
                try InteractivePagePolicy.resolveAsset(
                    url: rawURL,
                    expectedToken: token,
                    rootDirectory: cwd,
                    agentWorkingDirectory: cwd
                ),
                "resolveAsset must refuse \(badFile) inside eligible cwd"
            )
        }
    }

    func testAgentInfoWorkingDirectoryPrefersForegroundCwd() throws {
        let decoder = JSONDecoder()

        let withBoth = try decoder.decode(
            AgentInfo.self,
            from: Data(#"{"pane_id":"w1:p1","cwd":"/home/x/repo","foreground_cwd":"/home/x/.cache/worktrees/app"}"#.utf8)
        )
        XCTAssertEqual(withBoth.cwd, "/home/x/repo")
        XCTAssertEqual(withBoth.foregroundCwd, "/home/x/.cache/worktrees/app")
        XCTAssertEqual(withBoth.workingDirectory, "/home/x/.cache/worktrees/app")

        let withCwdOnly = try decoder.decode(
            AgentInfo.self,
            from: Data(#"{"pane_id":"w1:p2","cwd":"/var/www/shop"}"#.utf8)
        )
        XCTAssertNil(withCwdOnly.foregroundCwd)
        XCTAssertEqual(withCwdOnly.workingDirectory, "/var/www/shop")

        let guestWithoutCwd = try decoder.decode(
            AgentInfo.self,
            from: Data(#"{"pane_id":"w1:p3","name":"shared"}"#.utf8)
        )
        XCTAssertNil(guestWithoutCwd.cwd)
        XCTAssertNil(guestWithoutCwd.foregroundCwd)
        XCTAssertNil(guestWithoutCwd.workingDirectory)
    }

    func testNavigationPolicyFreezesMainFrameAndRefusesSubframes() throws {
        let token = "0123456789abcdef0123456789abcdef"
        let other = "fedcba9876543210fedcba9876543210"
        let entry = try XCTUnwrap(InteractivePagePolicy.pageURL(token: token, relativePath: "index.html"))

        // Initial load of exact entry URL allowed once.
        XCTAssertTrue(InteractivePagePolicy.allowsNavigation(
            url: entry, isMainFrame: true, expectedToken: token, entryURL: entry, didStartInitialLoad: false
        ))
        // After initial load, reloading or navigating even to same URL without fragment is cancelled.
        XCTAssertFalse(InteractivePagePolicy.allowsNavigation(
            url: entry, isMainFrame: true, expectedToken: token, entryURL: entry, didStartInitialLoad: true
        ))
        // Same-document fragment navigation is allowed.
        let anchor = try XCTUnwrap(URL(string: "herdrup-page://\(token)/index.html#section-2"))
        XCTAssertTrue(InteractivePagePolicy.allowsNavigation(
            url: anchor, isMainFrame: true, expectedToken: token, entryURL: entry, didStartInitialLoad: true
        ))

        // External, cross-token, query-leak, and subframe navigations are all refused.
        for bad in [
            "https://evil.example/?leak=1",
            "http://127.0.0.1:9999/exfil",
            "file:///etc/passwd",
            "herdrup-page://\(other)/index.html",
            "herdrup-page://\(token)/index.html?leak=1",
            "herdrup-page://\(token)/other.html",
        ] {
            let url = try XCTUnwrap(URL(string: bad))
            XCTAssertFalse(InteractivePagePolicy.allowsNavigation(
                url: url, isMainFrame: true, expectedToken: token, entryURL: entry, didStartInitialLoad: true
            ), "main frame must refuse \(bad)")
            XCTAssertFalse(InteractivePagePolicy.allowsNavigation(
                url: url, isMainFrame: false, expectedToken: token, entryURL: entry, didStartInitialLoad: true
            ), "subframe must refuse \(bad)")
        }
        // Even about:blank / entry URL in a subframe is refused (`frame-src 'none'`).
        XCTAssertFalse(InteractivePagePolicy.allowsNavigation(
            url: URL(string: "about:blank"), isMainFrame: false, expectedToken: token, entryURL: entry, didStartInitialLoad: true
        ))
    }

    func testPageHostMessageSchemaIsStrictlyBounded() {
        XCTAssertEqual(PageHostMessage.decode(["type": "alive"]), .alive)
        XCTAssertEqual(PageHostMessage.decode(["type": "crashed"]), .crashed)
        XCTAssertEqual(PageHostMessage.decode(["type": "height", "value": 420]), .height(420))
        XCTAssertEqual(PageHostMessage.decode(["type": "height", "value": 320.5]), .height(320.5))

        XCTAssertNil(PageHostMessage.decode(["type": "height", "value": true]))
        XCTAssertNil(PageHostMessage.decode(["type": "height", "value": -1]))
        XCTAssertNil(PageHostMessage.decode(["type": "height", "value": 99_999]))
        XCTAssertNil(PageHostMessage.decode(["type": "height", "value": Double.nan]))
        XCTAssertNil(PageHostMessage.decode(["type": "height", "value": 100, "extra": "x"]))
        XCTAssertNil(PageHostMessage.decode(["type": "alive", "cmd": "rm -rf /"]))
        XCTAssertNil(PageHostMessage.decode(["type": "send_message", "text": "pwn"]))
        XCTAssertNil(PageHostMessage.decode(["type": "read_file", "path": "/etc/passwd"]))
        XCTAssertNil(PageHostMessage.decode("not a dict"))
    }

    private static func matches(_ pattern: String, _ url: String) -> Bool {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return false
        }
        return re.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
    }
}
