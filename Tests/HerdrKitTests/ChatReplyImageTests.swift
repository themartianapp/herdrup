import Foundation
import XCTest
@testable import HerdrKit

final class ChatReplyImageTests: XCTestCase {
    /// Deterministic Numerical Recipes LCG (identical across platforms).
    private struct LCG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
    }

    // MARK: - Path normalization

    func testNormalizeLocalImagePathAcceptsValidAbsoluteAndFileURIs() {
        XCTAssertEqual(ChatReplyImage.normalizeLocalImagePath("/tmp/shot.png"), "/tmp/shot.png")
        XCTAssertEqual(ChatReplyImage.normalizeLocalImagePath("  /tmp/./a//b.png  "), "/tmp/a/b.png")
        XCTAssertEqual(ChatReplyImage.normalizeLocalImagePath("file:///tmp/my%20file.png"), "/tmp/my file.png")
        XCTAssertEqual(ChatReplyImage.normalizeLocalImagePath("FILE://LOCALHOST/var/tmp/pic%2B1.webp"), "/var/tmp/pic+1.webp")
        XCTAssertEqual(ChatReplyImage.normalizeLocalImagePath("/tmp/日本語/chart (2).jpg"), "/tmp/日本語/chart (2).jpg")
    }

    func testNormalizeLocalImagePathRejectsUnsafePathsAndRemoteSchemes() {
        let rejected = [
            "",
            "   ",
            "/",
            "///",
            "/./",
            "relative/shot.png",
            "./shot.png",
            "../shot.png",
            "/tmp/../etc/passwd",
            "/tmp/a/../../etc/passwd",
            "file:///tmp/%2e%2e/etc/passwd",
            "file://evil.example/tmp/shot.png",
            "file://127.0.0.1/tmp/shot.png",
            "file:///tmp/bad%ZZ.png",
            "file:///tmp/truncated%2",
            "file:///tmp/nul%00byte.png",
            "http://example.com/a.png",
            "https://example.com/a.png",
            "data:image/png;base64,iVBORw0KGgo=",
            "javascript:alert(1)",
            "/tmp/has\nnewline.png",
            "/tmp/has\rcarriage.png",
            "/tmp/has\ttab.png",
            "/tmp/has\u{0000}nul.png",
            "/tmp/has\u{007F}del.png",
            "\\\\server\\share\\shot.png",
            "/" + String(repeating: "a", count: ChatReplyImage.maxPathBytes + 1),
        ]
        for raw in rejected {
            XCTAssertNil(ChatReplyImage.normalizeLocalImagePath(raw), "must reject: \(raw.debugDescription)")
        }
    }

    // MARK: - Full-document extraction (matches herdr inline_images.rs)

    func testExtractsMarkdownAndHTMLImagesSkippingCodeAndComments() {
        let md = #"""
        Here is the screenshot:
        ![Login screen](/tmp/shot-1.png)
        ![With title](/var/tmp/shot-2.jpg "Chart title")
        ![With spaces](</tmp/my folder/shot (3).webp>)
        ![Nested [v2] alt](file:///tmp/my%20file.png)
        ![Balanced parens](/tmp/plot(v1).png 'Single title')
        <img src="/tmp/html-shot.png" alt="HTML shot" width="400" />
        <IMG alt="cap" SRC='/tmp/a&amp;b.gif'>
        <img src=/tmp/unquoted.png alt=unquoted>

        Must ignore everything below:
        `![inline code](/tmp/ignore-inline.png)`
        ``<img src="/tmp/ignore-inline-html.png">``
        <!-- <img src="/tmp/ignore-comment.png"> -->
        \! [not escaped space](/tmp/ignore-space.png)
        \![escaped bang](/tmp/ignore-escaped.png)
        ```markdown
        ![in fenced backticks](/tmp/ignore-fence-1.png)
        <img src="/tmp/ignore-fence-2.png">
        ```
        ~~~html
        <img src="/tmp/ignore-tilde.png">
        ~~~
        > ```
        > ![in quoted fence](/tmp/ignore-quoted-fence.png)
        > ```
        ![remote](https://example.com/a.png)
        ![relative](relative/shot.png)
        ![traversal](/tmp/a/../etc/passwd)
        ![remote file](file://evil.example/share/shot.png)
        """#

        XCTAssertEqual(ChatReplyImage.extractLocalImagePaths(md), [
            "/tmp/shot-1.png",
            "/var/tmp/shot-2.jpg",
            "/tmp/my folder/shot (3).webp",
            "/tmp/my file.png",
            "/tmp/plot(v1).png",
            "/tmp/html-shot.png",
            "/tmp/a&b.gif",
            "/tmp/unquoted.png",
        ])
    }

    func testEscapedBackslashAndUnclosedPrefixes() {
        XCTAssertEqual(
            ChatReplyImage.extractLocalImagePaths(#"\\![ok](/tmp/ok.png) and \![no](/tmp/no.png)"#),
            ["/tmp/ok.png"]
        )
        let md = "![broken [bracket then ![ok1](/tmp/ok1.png)\n\n<img alt=\"unclosed\n\n<img src=\"/tmp/ok2.png\">"
        XCTAssertEqual(ChatReplyImage.extractLocalImagePaths(md), ["/tmp/ok1.png", "/tmp/ok2.png"])
    }

    /// The public gate the Chat view checks before parsing agrees with the scanner byte for byte:
    /// alt text opening with a combining mark or a ZWJ joins `[` into one Character, which a
    /// Character-level `contains("![")` misses although the scanner finds the image.
    func testPrefilterMatchesBytesNotCharacters() {
        for text in ["![\u{301}diagram](/tmp/a.png)", "![\u{200D}x](/tmp/b.png)", "see <IMG src=\"/tmp/c.png\">"] {
            XCTAssertFalse(ChatReplyImage.extractLocalImagePaths(text).isEmpty, text)
            XCTAssertTrue(ChatReplyImage.mayContainImage(text), text)
        }
        for text in ["", "!", "[!", "! [x](/tmp/a.png)", "<im", "<i mg", "plain prose"] {
            XCTAssertFalse(ChatReplyImage.mayContainImage(text), text)
        }
        XCTAssertTrue(ChatReplyImage.mayContainImage("<<img"))
    }

    // MARK: - ChatMarkdown.blocks integration

    func testParseImagesDefaultsFalseAndProtectsNonRepliesAndGram() {
        let md = "Before ![shot](/tmp/shot.png) after\n\n<img src=\"/tmp/b.png\" alt=\"B\">"
        XCTAssertEqual(ChatMarkdown.blocks(md), [
            .paragraph("Before ![shot](/tmp/shot.png) after"),
            .paragraph("<img src=\"/tmp/b.png\" alt=\"B\">"),
        ])
        XCTAssertEqual(GramText.proseBlocks(md), [
            .paragraph("Before ![shot](/tmp/shot.png) after"),
            .paragraph("<img src=\"/tmp/b.png\" alt=\"B\">"),
        ])
    }

    func testParseImagesEmitsImageBlocksPreservingSurroundingProse() {
        let md = #"""
        Look at this chart:
        ![Latency [p99]](/tmp/chart.png "P99")
        And compare with <img alt="A &amp; B" src='/tmp/compare(1).webp' /> right here.

        Keep `![code](/tmp/in-code.png)` inline and ![remote](https://example.com/r.png) as prose.

        ```html
        <img src="/tmp/in-fence.png" alt="no">
        ```
        """#

        let blocks = ChatMarkdown.blocks(md, parseImages: true)
        XCTAssertEqual(blocks, [
            .paragraph("Look at this chart:"),
            .image(path: "/tmp/chart.png", alt: "Latency [p99]"),
            .paragraph("And compare with"),
            .image(path: "/tmp/compare(1).webp", alt: "A & B"),
            .paragraph("right here."),
            .paragraph("Keep `![code](/tmp/in-code.png)` inline and ![remote](https://example.com/r.png) as prose."),
            .code(language: "html", #"<img src="/tmp/in-fence.png" alt="no">"#),
        ])
    }

    func testMultiParagraphHTMLCommentSkipsImagesWhileUnclosedCommentDoesNot() {
        let closed = """
        <!--
        ![hidden1](/tmp/hidden1.png)

        ![hidden2](/tmp/hidden2.png)
        -->
        ![visible](/tmp/visible.png)
        """
        let closedImages = ChatMarkdown.blocks(closed, parseImages: true).compactMap { block -> String? in
            if case .image(let path, _) = block { return path }
            return nil
        }
        XCTAssertEqual(closedImages, ["/tmp/visible.png"])

        let unclosed = "<!-- unclosed comment\n\n![still-ok](/tmp/still-ok.png)"
        let unclosedImages = ChatMarkdown.blocks(unclosed, parseImages: true).compactMap { block -> String? in
            if case .image(let path, _) = block { return path }
            return nil
        }
        XCTAssertEqual(unclosedImages, ["/tmp/still-ok.png"])
    }

    func testMultilineHTMLImgTagAndEntityDecoding() {
        let md = """
        <IMG
          alt="Plot &#x26; diff"
          src="/tmp/dir/a&amp;b&#46;png"
        />
        """
        XCTAssertEqual(ChatMarkdown.blocks(md, parseImages: true), [
            .image(path: "/tmp/dir/a&b.png", alt: "Plot & diff"),
        ])
    }

    func testParseImagesExtractsFromListItemsAndBlockquotesAndSkipsCodeAndComments() {
        let md = """
        - ![e](/tmp/e.png)
        - Caption ![e](/tmp/e.png)
        - Keep `![code](/tmp/in-code.png)` and ![remote](https://example.com/r.png)
        - <!-- ![hidden-item](/tmp/hidden-item.png) --> visible ![ok](/tmp/ok.png)

        > ![f](/tmp/f.png)

        > Quoted before ![g](/tmp/g.png) after

        > `![quoted-code](/tmp/quoted-code.png)`
        > <!-- ![quoted-comment](/tmp/quoted-comment.png) -->

        > ```
        > ![quoted-fence](/tmp/quoted-fence.png)
        > ```
        """

        // parseImages: false leaves lists and quotes completely literal.
        let literal = ChatMarkdown.blocks(md, parseImages: false)
        if case .list(_, _, let literalItems) = literal.first {
            XCTAssertEqual(literalItems.map(\.text), [
                "![e](/tmp/e.png)",
                "Caption ![e](/tmp/e.png)",
                "Keep `![code](/tmp/in-code.png)` and ![remote](https://example.com/r.png)",
                "<!-- ![hidden-item](/tmp/hidden-item.png) --> visible ![ok](/tmp/ok.png)",
            ])
            XCTAssertTrue(literalItems.allSatisfy(\.images.isEmpty))
        } else {
            XCTFail("expected list block first")
        }
        XCTAssertTrue(literal.contains(.quote("![f](/tmp/f.png)")))

        // parseImages: true extracts local images from list items and blockquotes.
        let parsed = ChatMarkdown.blocks(md, parseImages: true)
        XCTAssertEqual(parsed, [
            .list(ordered: false, start: 1, items: [
                ChatMarkdownListItem(
                    text: "",
                    images: [ChatReplyImage.Reference(path: "/tmp/e.png", alt: "e")]
                ),
                ChatMarkdownListItem(
                    text: "Caption",
                    images: [ChatReplyImage.Reference(path: "/tmp/e.png", alt: "e")]
                ),
                ChatMarkdownListItem(
                    text: "Keep `![code](/tmp/in-code.png)` and ![remote](https://example.com/r.png)"
                ),
                ChatMarkdownListItem(
                    text: "<!-- ![hidden-item](/tmp/hidden-item.png) --> visible",
                    images: [ChatReplyImage.Reference(path: "/tmp/ok.png", alt: "ok")]
                ),
            ]),
            .image(path: "/tmp/f.png", alt: "f"),
            .quote("Quoted before"),
            .image(path: "/tmp/g.png", alt: "g"),
            .quote("after"),
            .quote("`![quoted-code](/tmp/quoted-code.png)`\n<!-- ![quoted-comment](/tmp/quoted-comment.png) -->"),
            .quote("```\n![quoted-fence](/tmp/quoted-fence.png)\n```"),
        ])
    }

    func testHTMLCommentStateTrackedAcrossHeadingsTablesListsAndQuotes() {
        let md = """
        # Heading <!-- start comment

        - ![hidden-in-list](/tmp/hidden-list.png)

        > ![hidden-in-quote](/tmp/hidden-quote.png)

        | Col | Val |
        | --- | --- |
        | end | --> |

        ![visible-after](/tmp/visible-after.png)
        """
        let blocks = ChatMarkdown.blocks(md, parseImages: true)
        var foundPaths: [String] = []
        for block in blocks {
            switch block {
            case .image(let path, _):
                foundPaths.append(path)
            case .list(_, _, let items):
                foundPaths.append(contentsOf: items.flatMap { $0.images.map(\.path) })
            default:
                break
            }
        }
        XCTAssertEqual(foundPaths, ["/tmp/visible-after.png"])
    }

    // MARK: - Seeded deterministic property/fuzz test (400 randomized + adversarial linear-time cases)

    func testSeededFuzzParserAndNormalizerInvariantsAndLinearRuntime() {
        var rng = LCG(state: 0x5EED_C4A7_1A6E_2026)
        let tokens = [
            "![", "]", "(", ")", "<", ">", "`", "``", "```", "~~~", "\\",
            "<img ", "<IMG ", "src=", "alt=", "\"", "'", "<!--", "-->", "\n", "\n\n", "> ",
            "/tmp/ok.png",
            "/tmp/../bad.png",
            "file:///tmp/a%20b.png",
            "file:///tmp/%2e%2e/bad.png",
            "file://evil.com/a.png",
            "https://example.com/a.png",
            "http://example.com/a.png",
            "data:image/png;base64,AAA",
            "javascript:alert(1)",
            "relative/path.png",
            "&amp;", "&#0;", "&#x2f;", "title", " ", "日本語",
            "![x](/tmp/valid.png)",
            "<img src=\"/tmp/h.webp\" alt=\"cap\">",
        ]

        let started = ContinuousClock.now
        for caseIndex in 0..<400 {
            let count = Int(rng.next() % 48) + 1
            var input = ""
            input.reserveCapacity(count * 8)
            for _ in 0..<count {
                let idx = Int(rng.next() % UInt64(tokens.count))
                input.append(tokens[idx])
            }

            let extracted = ChatReplyImage.extractLocalImagePaths(input)
            let blocks = ChatMarkdown.blocks(input, parseImages: true)
            let blockPaths = blocks.flatMap { block -> [String] in
                switch block {
                case .image(let path, _):
                    return [path]
                case .list(_, _, let items):
                    return items.flatMap { $0.images.map(\.path) }
                default:
                    return []
                }
            }

            for path in extracted + blockPaths {
                XCTAssertTrue(path.hasPrefix("/"), "case \(caseIndex): non-absolute \(path)")
                XCTAssertGreaterThan(path.count, 1, "case \(caseIndex): root path leaked")
                XCTAssertLessThanOrEqual(path.utf8.count, ChatReplyImage.maxPathBytes, "case \(caseIndex): overlong path")
                let parts = path.split(separator: "/")
                XCTAssertFalse(parts.isEmpty, "case \(caseIndex): missing filename \(path)")
                XCTAssertFalse(parts.contains(".."), "case \(caseIndex): traversal leaked \(path)")
                XCTAssertFalse(parts.contains("."), "case \(caseIndex): unnormalized dot leaked \(path)")
                XCTAssertFalse(path.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }), "case \(caseIndex): control char leaked")
                let lower = path.lowercased()
                XCTAssertFalse(lower.hasPrefix("http://"), "case \(caseIndex): http leaked \(path)")
                XCTAssertFalse(lower.hasPrefix("https://"), "case \(caseIndex): https leaked \(path)")
                XCTAssertFalse(lower.hasPrefix("data:"), "case \(caseIndex): data scheme leaked \(path)")
                XCTAssertFalse(lower.hasPrefix("file://"), "case \(caseIndex): unnormalized file:// leaked \(path)")
            }
        }

        // Adversarial quadratic-blowup inputs must complete in milliseconds.
        let unclosedTicks = String(repeating: "`a", count: 20_000)
        XCTAssertTrue(ChatReplyImage.extractLocalImagePaths(unclosedTicks).isEmpty)
        XCTAssertEqual(ChatMarkdown.blocks(unclosedTicks, parseImages: true), [.paragraph(unclosedTicks)])

        let unclosedImgs = String(repeating: "![x", count: 20_000)
        XCTAssertTrue(ChatReplyImage.extractLocalImagePaths(unclosedImgs).isEmpty)
        XCTAssertEqual(ChatMarkdown.blocks(unclosedImgs, parseImages: true), [.paragraph(unclosedImgs)])

        let unclosedHTML = String(repeating: "<img src=", count: 20_000)
        XCTAssertTrue(ChatReplyImage.extractLocalImagePaths(unclosedHTML).isEmpty)
        XCTAssertEqual(ChatMarkdown.blocks(unclosedHTML, parseImages: true), [.paragraph(unclosedHTML)])

        let unclosedComments = String(repeating: "<!--", count: 20_000)
        XCTAssertTrue(ChatReplyImage.extractLocalImagePaths(unclosedComments).isEmpty)
        XCTAssertEqual(ChatMarkdown.blocks(unclosedComments, parseImages: true), [.paragraph(unclosedComments)])

        // Adversarial trailing closer (defeats naive "no closer anywhere" memoization).
        let trailingBracket = String(repeating: "![x", count: 20_000) + "]"
        XCTAssertTrue(ChatReplyImage.extractLocalImagePaths(trailingBracket).isEmpty)
        let trailingGt = String(repeating: "<img src=", count: 20_000) + ">"
        XCTAssertTrue(ChatReplyImage.extractLocalImagePaths(trailingGt).isEmpty)
        let unclosedParens = String(repeating: "![x](/a", count: 20_000)
        XCTAssertTrue(ChatReplyImage.extractLocalImagePaths(unclosedParens).isEmpty)

        let elapsed = ContinuousClock.now - started
        XCTAssertLessThan(elapsed, .seconds(5), "parser took too long: \(elapsed)")
    }

    func testAdversarialLargeInputsCompleteInLinearTime() {
        let cases: [(name: String, input: String, expectedPaths: [String])] = [
            ("repeated_md_open_1mb", String(repeating: "![a](", count: 200_000) + ")", []),
            ("repeated_md_slash_1mb", String(repeating: "![a](/x", count: 140_000) + ")", ["/x"]),
            ("repeated_md_nested_paren_1mb", String(repeating: "![a](/x(", count: 120_000) + ")", []),
            ("repeated_md_title_open_1mb", String(repeating: "![a](/x \"", count: 100_000) + "\")", ["/x"]),
            ("repeated_html_img_1mb", String(repeating: "<img src=", count: 100_000) + ">", []),
        ]
        for entry in cases {
            let started = ContinuousClock.now
            XCTAssertEqual(ChatReplyImage.extractLocalImagePaths(entry.input), entry.expectedPaths, entry.name)
            let blocks = ChatMarkdown.blocks(entry.input, parseImages: true)
            let blockPaths = blocks.compactMap { block -> String? in
                if case .image(let path, _) = block { return path }
                return nil
            }
            XCTAssertEqual(blockPaths, entry.expectedPaths, entry.name)
            let elapsed = ContinuousClock.now - started
            XCTAssertLessThan(elapsed, .seconds(2), "\(entry.name) took too long: \(elapsed)")
        }
    }
}
