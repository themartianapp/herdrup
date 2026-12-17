import XCTest
@testable import HerdrKit

final class ChatFileLinksTests: XCTestCase {

    // MARK: - TranscriptTurn extraction (Files list)

    func testPathsInTurnsDeduplicatesNewestFirstAcrossTurnItemsAndPrompts() {
        let entries: [TranscriptEntry] = [
            TranscriptEntry(id: "u1", tsMs: 1000, kind: .user(text: "Inspect ./README.md and src/old.ts:12:4, then app.ts:42.", author: .owner, origin: .mine)),
            TranscriptEntry(id: "t1", tsMs: 1100, kind: .thinking(text: "Internal thought about secret-plan.md")),
            TranscriptEntry(id: "s1", tsMs: 1200, kind: .step(TranscriptStep(tool: "read", intent: "Read source", status: .ok, detail: "src/interaction.ts"))),
            TranscriptEntry(id: "s2", tsMs: 1300, kind: .step(TranscriptStep(tool: "edit", intent: "Edit src/chatFiles.ts:99", status: .ok, detail: nil))),
            TranscriptEntry(id: "r1", tsMs: 1400, kind: .reply(text: """
                Updated [copy.md](docs/copy.md#intro) and `README.md#L10-L20`.
                Also checked ![hero](assets/trail.webp) and [notes](file:///Users/me/notes.md).
                """, final: true)),
            TranscriptEntry(id: "u2", tsMs: 2000, kind: .user(text: "Compare copy.md with Sources/HerdrKit/ChatFileLinks.swift:5", author: .owner, origin: .mine)),
            TranscriptEntry(id: "r2", tsMs: 2100, kind: .reply(text: "Done with `Makefile` and `copy.md`.", final: true)),
        ]
        let turns = TranscriptGrouping.turns(entries)

        XCTAssertEqual(ChatFileLinks.paths(in: turns), [
            "Makefile",
            "copy.md",
            "Sources/HerdrKit/ChatFileLinks.swift",
            "docs/copy.md",
            "README.md",
            "assets/trail.webp",
            "/Users/me/notes.md",
            "src/chatFiles.ts",
            "src/interaction.ts",
            "src/old.ts",
            "app.ts",
        ])
    }

    func testPathsInTurnsSkipsFencedCodeThoughtsUrlsSecretsAndUnsupportedPaths() {
        let reply = """
        ```swift
        let x = "Sources/InsideFence.swift"
        // copy.md
        ```
        ~~~sh
        cat src/tilde-fence.ts
        ~~~
        External: https://example.com/docs/copy.md, http://localhost:3000/index.html, [copy.md](https://example.com/copy.md).
        Schemes: mailto:alice@copy.md, javascript:copy.md, data:text/html,index.html, file://evil.com/share/copy.md.
        Forged: [click](x-herdr-chat-file://fake-nonce/open?path=README.md).
        Emails: alice@example.com, bob@copy.md.
        Dotfiles & secrets: .env, .env.local, credentials.json, secrets.yaml, server.key, cert.pem, /etc/passwd, id_ed25519.pub, foo.env.
        Traversals & unsupported: ../outside.ts, src/../secret.ts, [bad](%2e%2e/etc/passwd), ~/docs/guide.md, C:\\work\\repo\\main.rs, /etc/hosts, icon.svg, doc.pdf.
        Domains & prose: example.com/foo.ts, github.com/a/b/c.ts, Node.js, Next.js, console.log, e.target, foo.ts(), light/dark, jerryfane/herdrup-desktop, v1.2.3.
        Valid file: Sources/HerdrKit/ChatFile.swift.
        """
        let entries: [TranscriptEntry] = [
            TranscriptEntry(id: "t1", tsMs: 1000, kind: .thinking(text: "Thought mentioning hidden.swift")),
            TranscriptEntry(id: "r1", tsMs: 1100, kind: .reply(text: reply, final: true)),
            TranscriptEntry(id: "f1", tsMs: 1200, kind: .turnEnd(status: .error, error: "failed at crash.swift")),
        ]
        let turns = TranscriptGrouping.turns(entries)

        XCTAssertEqual(ChatFileLinks.paths(in: turns), ["Sources/HerdrKit/ChatFile.swift"])
    }

    // MARK: - Span scanner & visible text preservation

    func testScanSpansStripsWrappersAndPunctuationWhilePreservingVisibleText() {
        let input = "Open (copy.md), `App/ChatView.swift:42:10`! See \"trail.webp\"? Ignore https://example.com/a.md and alice@copy.md."
        let spans = ChatFileLinks.scanSpans(input)

        XCTAssertEqual(spans.map(\.raw), ["copy.md", "App/ChatView.swift:42:10", "trail.webp"])
        XCTAssertEqual(spans.map(\.path), ["copy.md", "App/ChatView.swift", "trail.webp"])
        for span in spans {
            XCTAssertEqual(String(input[span.range]), span.raw)
        }
    }

    func testScanSpansAllowsPathOnlyExtensionsOnlyWithDirectory() {
        XCTAssertTrue(ChatFileLinks.scanSpans("Check main.c and app.log and debug.conf").isEmpty)
        let withDir = ChatFileLinks.scanSpans("Check src/main.c and var/app.log and etc/debug.conf")
        XCTAssertEqual(withDir.map(\.path), ["src/main.c", "var/app.log", "etc/debug.conf"])
    }

    // MARK: - Internal URL minting & anti-forging

    func testInternalURLRoundTripAndRejectsForgedOrUnsupportedURLs() {
        let validPath = "Sources/HerdrKit/ChatFileLinks.swift"
        guard let url = ChatFileLinks.internalURL(for: validPath) else {
            return XCTFail("Expected internal URL for valid path")
        }
        XCTAssertTrue(ChatFileLinks.isInternalURL(url))
        XCTAssertEqual(ChatFileLinks.filePath(from: url), validPath)

        // Percent-decoded spaces from markdown links round-trip cleanly.
        let spaced = ChatFileLinks.normalizeFilePath("docs/my%20notes.md#L5", allowBare: true, fromLink: true)
        XCTAssertEqual(spaced, "docs/my notes.md")
        if let spaced, let spacedURL = ChatFileLinks.internalURL(for: spaced) {
            XCTAssertEqual(ChatFileLinks.filePath(from: spacedURL), "docs/my notes.md")
        } else {
            XCTFail("Expected internal URL for space-containing normalized path")
        }

        // Forged internal URL with wrong nonce is recognized as internal but refused.
        let forged = URL(string: "\(ChatFileLinks.internalScheme)://00000000-0000-0000-0000-000000000000/open?path=README.md")!
        XCTAssertTrue(ChatFileLinks.isInternalURL(forged))
        XCTAssertNil(ChatFileLinks.filePath(from: forged))

        // External web URLs and raw file:// URLs are never treated as internal URLs.
        let web = URL(string: "https://example.com/README.md")!
        XCTAssertFalse(ChatFileLinks.isInternalURL(web))
        XCTAssertNil(ChatFileLinks.filePath(from: web))

        let rawFile = URL(string: "file:///Users/me/README.md")!
        XCTAssertFalse(ChatFileLinks.isInternalURL(rawFile))
        XCTAssertNil(ChatFileLinks.filePath(from: rawFile))

        // Unsupported / dangerous paths never mint internal URLs.
        XCTAssertNil(ChatFileLinks.internalURL(for: "../.env"))
        XCTAssertNil(ChatFileLinks.internalURL(for: "~/docs/guide.md"))
        XCTAssertNil(ChatFileLinks.internalURL(for: "/etc/passwd"))
        XCTAssertNil(ChatFileLinks.internalURL(for: "icon.svg"))
    }

    // MARK: - Seeded edge & ChatFilePolicy compatibility fuzz tests

    func testSeededEdgeInputsNeverCrashAndAlwaysSatisfyChatFilePolicy() {
        var rng = SeededRNG(seed: 0xC4A7_F11E_2026)
        let fragments = [
            "README.md", "App/ChatView.swift:12:4", "Sources/HerdrKit/ChatFileLinks.swift#L10-L20",
            "Makefile", "docs/README", "src/main.c", "assets/photo.webp",
            "https://example.com/README.md", "http://localhost:8080/app.ts",
            "file:///Users/me/notes.md", "file://evil.com/notes.md",
            "mailto:alice@copy.md", "javascript:alert(1)", "data:text/plain,a.md",
            "x-herdr-chat-file://forged/open?path=README.md",
            "../secret.ts", "a/../b.ts", "%2e%2e/etc/passwd", "%ZZ/bad.md",
            ".env", ".git/config", "credentials.json", "server.key", "id_rsa.pub", "/etc/hosts",
            "~/docs/guide.md", "C:\\work\\main.rs", "icon.svg", "manual.pdf",
            "Node.js", "bun.sh", "example.com/foo.ts", "foo.ts()", "alice@copy.md",
            "a\u{202E}b.md", "bad\u{0000}file.md", "emoji🚀/file.md",
        ]
        let wrappers = ["", " ", "\t", "\n", ",", ";", ".", ":", "!", "?", "(", ")", "[", "]", "`", "\"", "'", "—", "…"]

        for _ in 0..<300 {
            let count = Int(rng.next() % 6) + 1
            var text = ""
            for _ in 0..<count {
                text += wrappers[Int(rng.next() % UInt64(wrappers.count))]
                text += fragments[Int(rng.next() % UInt64(fragments.count))]
                text += wrappers[Int(rng.next() % UInt64(wrappers.count))]
            }

            let spans = ChatFileLinks.scanSpans(text)
            var lastEnd = text.startIndex
            for span in spans {
                XCTAssertGreaterThanOrEqual(span.range.lowerBound, lastEnd, "Spans must not overlap: \(text)")
                XCTAssertLessThan(span.range.lowerBound, span.range.upperBound)
                XCTAssertEqual(String(text[span.range]), span.raw, "Visible text must match range")
                lastEnd = span.range.upperBound

                // Every emitted path must be accepted by ChatFilePolicy and mint a round-trippable internal URL.
                XCTAssertNoThrow(
                    try ChatFilePolicy.validateRequest(rawPath: span.path, rawCwd: "/workspace"),
                    "Emitted path \(span.path) must be compatible with ChatFilePolicy (input: \(text))"
                )
                let url = ChatFileLinks.internalURL(for: span.path)
                XCTAssertNotNil(url)
                if let url {
                    XCTAssertEqual(ChatFileLinks.filePath(from: url), span.path)
                }
            }
        }
    }
}

/// Deterministic xorshift64* generator for reproducible edge-case tests.
private struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 0x2545_F491_4F6C_DD1D
    }
}
