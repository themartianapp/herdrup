import XCTest
@testable import HerdrKit

final class ChatFileLinksTests: XCTestCase {

    func testShellVariablesAreNotOpenablePaths() {
        let spans = ChatFileLinks.scanSpans("$S/apple-receipt.txt or artifacts/receipt.txt")
        XCTAssertEqual(spans.map(\.path), ["artifacts/receipt.txt"])
    }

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

    // MARK: - Links to files the app may not show

    func testEveryLinkToALocalFileNamesItsPath() {
        let paths = [
            "/work/model.bin": "/work/model.bin", "file:///work/my%20model.bin#top": "/work/my model.bin",
            "build/": "build/", "/work/.hidden.md": "/work/.hidden.md", "../other/model.bin": "../other/model.bin",
            ".env": ".env", "~/notes.md": "~/notes.md", "report.pdf": "report.pdf", "main.c:10": "main.c",
            "./server.log:3:7": "server.log", "/home/x/.cache/app/foo.ts:12": "/home/x/.cache/app/foo.ts",
        ]
        for (href, path) in paths { XCTAssertEqual(ChatFileLinks.linkedPath(href), path, href) }
        for href in [
            "https://example.com/model.bin", "//example.com/model.bin", "file://other-host/model.bin", "file:////evil/x",
            "mailto:a@example.com", "a@example.com", "javascript:x", "#top", "www.example.com", "example.com/docs",
            "example.com:8080", "example.com:8080/docs", "localhost:3000", "127.0.0.1:8080", "127.0.0.1:8080/docs", "tel:12345",
        ] { XCTAssertNil(ChatFileLinks.linkedPath(href), href) }
    }

    func testARefusedFileSaysWhy() {
        func why(_ path: String, _ cwd: String? = "/work") -> String? { ChatFile.refusal(for: path, cwd: cwd) }
        XCTAssertEqual(why("build/"), ChatFileError.notRegularFile.description)
        XCTAssertEqual(why("/work/.hidden.md"), ChatFileError.hiddenFileNotAllowed.description)
        XCTAssertEqual(why("../other/model.bin"), ChatFileError.pathTraversalNotAllowed.description)
        XCTAssertEqual(why(".env"), ChatFileError.secretFileNotAllowed.description)
        XCTAssertEqual(why("~/notes.md"), ChatFileError.homeRelativeNotAllowed.description)
        XCTAssertEqual(why("/etc/hosts"), ChatFileError.blockedSystemPath.description)
        // The viewer shows these, or says itself that it cannot.
        for path in ["/work/model.bin", "report.pdf", "main.c"] { XCTAssertNil(why(path), path) }
        XCTAssertNil(why("/home/x/.cache/app/foo.ts", "/home/x/.cache/app"))
        XCTAssertTrue(ChatFile.hasTextOrImagePreview("main.c"))
        XCTAssertFalse(ChatFile.hasTextOrImagePreview("report.pdf"))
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
