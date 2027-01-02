import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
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

        Keep `![code](/tmp/in-code.png)` inline and ![remote](http://example.com/r.png) as prose.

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
            .paragraph("Keep `![code](/tmp/in-code.png)` inline and ![remote](http://example.com/r.png) as prose."),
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
        - Keep `![code](/tmp/in-code.png)` and ![remote](http://example.com/r.png)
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
                "Keep `![code](/tmp/in-code.png)` and ![remote](http://example.com/r.png)",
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
                    text: "Keep `![code](/tmp/in-code.png)` and ![remote](http://example.com/r.png)"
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
                foundPaths.append(contentsOf: items.flatMap { $0.images.compactMap(\.path) })
            default:
                break
            }
        }
        XCTAssertEqual(foundPaths, ["/tmp/visible-after.png"])
    }

    // MARK: - Pictures from the web

    private func web(_ address: String) throws -> ChatWebImage.Address {
        try XCTUnwrap(ChatWebImage.Address(address), address)
    }

    func testWebImagesAreBlocksOutsideCodeAndComments() throws {
        let md = #"""
        Look: ![Chart](https://img.example.com/a.png "Title") and
        <IMG alt="A &amp; B" src='https://img.example.com/b?x=1&amp;y=2&amp;amp;z=3'>

        - Item ![c](https://img.example.com/c.png)

        > ![d](HTTPS://IMG.example.com/d.png)

        `![no](https://img.example.com/code.png)` <!-- <img src="https://img.example.com/comment.png"> -->

        ```
        ![no](https://img.example.com/fence.png)
        ```
        """#
        XCTAssertEqual(ChatMarkdown.blocks(md, parseImages: true), [
            .paragraph("Look:"),
            .webImage(try web("https://img.example.com/a.png"), alt: "Chart"),
            .paragraph("and"),
            // Entities are decoded once.
            .webImage(try web("https://img.example.com/b?x=1&y=2&amp;z=3"), alt: "A & B"),
            .list(ordered: false, start: 1, items: [
                ChatMarkdownListItem(text: "Item", images: [
                    ChatReplyImage.Reference(source: .web(try web("https://img.example.com/c.png")), alt: "c"),
                ]),
            ]),
            .webImage(try web("HTTPS://IMG.example.com/d.png"), alt: "d"),
            .paragraph("`![no](https://img.example.com/code.png)` <!-- <img src=\"https://img.example.com/comment.png\"> -->"),
            .code(language: nil, "![no](https://img.example.com/fence.png)"),
        ])
        XCTAssertEqual(ChatReplyImage.extractLocalImagePaths(md), [])
        XCTAssertFalse(ChatMarkdown.blocks(md).contains { if case .webImage = $0 { return true } else { return false } },
                       "only replies show pictures")
    }

    /// A picture in a link is drawn like any other, and the link follows it as text.
    func testLinkAroundAPictureFollowsItAsText() throws {
        let a = ChatMarkdownBlock.webImage(try web("https://img.example.com/a.png"), alt: "Build")
        let b = ChatMarkdownBlock.webImage(try web("https://img.example.com/b.png"), alt: "")
        let pictureA = "![Build](https://img.example.com/a.png)", pictureB = "![](https://img.example.com/b.png)"
        for (md, blocks) in [
            ("[\(pictureA)](https://ci.example.com/x \"CI\")", [a, .paragraph("[Build](https://ci.example.com/x \"CI\")")]),
            // A row of badges, one without an alt text.
            ("[\(pictureA)](https://ci.example.com/x) [\(pictureB)](https://ci.example.com/y_z)",
             [a, .paragraph("[Build](https://ci.example.com/x)"),
              b, .paragraph("[https://ci.example.com/y&#95;z](https://ci.example.com/y_z)")]),
            ("See [\(pictureA)](/docs) for more.", [.paragraph("See"), a, .paragraph("[Build](/docs) for more.")]),
            ("[\(pictureA) **Status** \(pictureB)](/docs)", [a, b, .paragraph("[**Status**](/docs)")]),
            ("[![a\\]b](/tmp/a.png)](/docs)", [.image(path: "/tmp/a.png", alt: "a]b"), .paragraph("[a&#93;b](/docs)")]),
            ("[<img src=\"/tmp/a.png\" alt=\"A & B\">](/docs)",
             [.image(path: "/tmp/a.png", alt: "A & B"), .paragraph("[A &#38; B](/docs)")]),
            ("[1] [\(pictureA)](/docs)", [.paragraph("[1]"), a, .paragraph("[Build](/docs)")]),
            // Not a link: the text around the picture stays as written.
            ("\\[\(pictureA)](/docs)", [.paragraph("\\["), a, .paragraph("](/docs)")]),
            ("[\(pictureA)](/docs", [.paragraph("["), a, .paragraph("](/docs")]),
        ] as [(String, [ChatMarkdownBlock])] {
            XCTAssertEqual(ChatMarkdown.blocks(md, parseImages: true), blocks, md)
        }
        XCTAssertEqual(ChatMarkdown.blocks("- Main [\(pictureA)](/docs) is green", parseImages: true), [
            .list(ordered: false, start: 1, items: [ChatMarkdownListItem(text: "Main [Build](/docs) is green", images: [
                ChatReplyImage.Reference(source: .web(try web("https://img.example.com/a.png")), alt: "Build"),
            ])]),
        ])
        XCTAssertEqual(ChatReplyImage.extractLocalImagePaths("[![a](/tmp/a.png)](/docs)"), ["/tmp/a.png"])
    }

    /// A web address has its entities decoded, once. A local path is compared as it is written.
    func testEntitiesInMarkdownAddresses() throws {
        XCTAssertEqual(
            ChatMarkdown.blocks("![a](https://img.example.com/b?x=1&amp;y=2&amp;amp;z=\\&lt;)", parseImages: true),
            [.webImage(try web("https://img.example.com/b?x=1&y=2&amp;z=&lt;"), alt: "a")])
        XCTAssertEqual(ChatMarkdown.blocks("![a](/tmp/a&amp;b.png)", parseImages: true),
                       [.image(path: "/tmp/a&amp;b.png", alt: "a")])
    }

    func testOtherAddressesAndUnfinishedTagsStayText() {
        for text in [
            "![a](http://example.com/a.png)", "![a](data:image/png;base64,AAAA)",
            "![a](blob:https://example.com/a)", "![a](javascript:alert)", "![a](https:///a.png)", "![a](https:a.png)",
            "![a](https://user@example.com/a.png)", "![a](https://user:pw@example.com/a.png)",
            "![a](https://example.com/a.png", "![a](https://example.com/", "<img src=\"https://example.com/a.png\"",
            "<img src=\"https://example.com/a&#10;b.png\">",
        ] {
            XCTAssertEqual(ChatMarkdown.blocks(text, parseImages: true), [.paragraph(text)], text)
        }
    }

    /// Steps, trees and stats draw an item's text only, so a list with a picture stays a list.
    func testImageInStepsIsNotLost() throws {
        let web = ChatReplyImage.Reference(source: .web(try web("https://img.example.com/a.png")), alt: "a")
        let local = ChatReplyImage.Reference(source: .local(path: "/tmp/a.png"), alt: "a")
        for (name, address, image) in ["steps", "tree", "stats"].flatMap({
            [($0, "https://img.example.com/a.png", web), ($0, "/tmp/a.png", local)]
        }) {
            let md = ":::\(name)\n- Build: done ![a](\(address))\n:::"
            guard case .section(_, let body)? = ChatMarkdown.blocks(md, parseImages: true).first,
                  case .list(_, _, let items)? = body.first
            else { XCTFail(name); continue }
            XCTAssertEqual(items.flatMap(\.images), [image], name)
        }
    }

    func testWebAddressLimitsAndHost() {
        let start = "https://example.com/"
        XCTAssertNotNil(ChatWebImage.Address(start + String(repeating: "a", count: 4096 - start.utf8.count)))
        XCTAssertNil(ChatWebImage.Address(start + String(repeating: "a", count: 4097 - start.utf8.count)))
        XCTAssertNil(ChatWebImage.Address("https://example.com/a\u{7}b"))
        XCTAssertNil(ChatWebImage.Address("//example.com/a.png"))
        // The host shown is the one the request goes to.
        XCTAssertEqual(ChatWebImage.Address("https://IMG.Example.com:8443/good.example/a.png")?.host, "img.example.com")
        XCTAssertEqual(ChatWebImage.Address("https://b\u{FC}cher.example/a.png")?.host, "xn--bcher-kva.example")
        XCTAssertNil(ChatWebImage.Address("https://good.example@evil.example/a.png"))
        XCTAssertNil(ChatWebImage.Address("https://good.example\\@evil.example/a.png"))
    }

    func testWebRedirectsStayOnPublicHTTPS() throws {
        for refused in [
            "https://localhost/a", "https://api.localhost/a", "https://printer.local/a", "https://printer.local./a",
            "https://mylocal/a", "https://router./a", "https://nas.lan/a", "https://nas.home.arpa/a", "https://home.arpa/a",
            "https://db.internal/a", "https://127.0.0.1/a", "https://127.1/a", "https://2130706433/a", "https://0x7f.1/a",
            "https://0.0.0.0/a", "https://10.1.2.3/a", "https://172.16.0.1/a", "https://172.31.0.1/a",
            "https://192.168.1.1/a", "https://169.254.169.254/a", "https://100.64.0.1/a", "https://[::1]/a",
            "https://[::]/a", "https://[fe80::1]/a", "https://[fd00::1]/a", "https://[::ffff:127.0.0.1]/a",
            "https://[::ffff:c0a8:101]/a", "https://[64:ff9b::a00:1]/a",
            "http://example.com/a", "ftp://example.com/a", "https://user@example.com/a",
        ] {
            XCTAssertThrowsError(try ChatWebImage.redirect(to: XCTUnwrap(URL(string: refused)), hop: 1), refused) {
                XCTAssertEqual($0 as? ChatWebImage.Failure, .refused, refused)
            }
        }
        for followed in [
            "https://example.com/a", "https://localhost.example.com/a", "https://lan.example.com/a", "https://172.32.0.1/a",
            "https://8.8.8.8/a", "https://[2606:4700::1111]/a",
        ] {
            XCTAssertEqual(try ChatWebImage.redirect(to: URL(string: followed), hop: 5).url.absoluteString, followed)
        }
        XCTAssertThrowsError(try ChatWebImage.redirect(to: URL(string: "https://example.com/a"), hop: 6)) {
            XCTAssertEqual($0 as? ChatWebImage.Failure, .unavailable)
        }
    }

    private static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D])

    func testWebPictureTypeComesFromFirstBytes() {
        func mime(_ bytes: [UInt8]) -> String? { ChatWebImage.mime(firstBytes: Data(bytes)) }
        XCTAssertEqual(ChatWebImage.mime(firstBytes: Self.png), "image/png")
        XCTAssertEqual(mime([0xFF, 0xD8, 0xFF, 0xE0] + Array(repeating: 0, count: 8)), "image/jpeg")
        XCTAssertEqual(mime(Array("GIF89a".utf8) + Array(repeating: 0, count: 6)), "image/gif")
        XCTAssertEqual(mime(Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WEBP".utf8)), "image/webp")
        for other in ["<svg xmlns=\"x\">", "<!doctype html>", "%PDF-1.7 page", "RIFF0000WAVE"] {
            XCTAssertNil(mime(Array(other.utf8)), other)
        }
    }

    func testWebLoadReadsThePictureAndSendsNothingElse() async throws {
        WebImageStub.reset(chunks: [Self.png.prefix(5), Self.png.dropFirst(5)], type: "text/html")
        let picture = try await ChatWebImage.load(try web("https://img.example.com/a.png"), protocolClasses: [WebImageStub.self])
        XCTAssertEqual(picture, ChatWebImage.Picture(data: Self.png, mime: "image/png"))
        let request = try XCTUnwrap(WebImageStub.requests.first)
        XCTAssertEqual(WebImageStub.requests.count, 1)
        for header in ["Cookie", "Authorization", "Referer"] { XCTAssertNil(request.value(forHTTPHeaderField: header)) }
        XCTAssertFalse(request.httpShouldHandleCookies)
    }

    func testWebLoadStopsAtWhatIsNotAllowed() async throws {
        func failure(_ address: String = "https://img.example.com/a.png", status: Int = 200, type: String = "image/png",
                     chunks: [Data]) async throws -> ChatWebImage.Failure? {
            WebImageStub.reset(chunks: chunks, type: type, status: status)
            do {
                _ = try await ChatWebImage.load(try web(address), protocolClasses: [WebImageStub.self])
                return nil
            } catch { return error as? ChatWebImage.Failure }
        }
        let refused = try await failure("https://192.168.1.1/a.png", chunks: [Self.png])
        XCTAssertEqual(refused, .refused)
        XCTAssertTrue(WebImageStub.requests.isEmpty, "a refused address is never asked")
        let page = try await failure(chunks: [Data("<html><body>Hello</body></html>".utf8)])
        XCTAssertEqual(page, .notPicture, "the site's own type does not count")
        let missing = try await failure(status: 404, chunks: [Self.png])
        XCTAssertEqual(missing, .unavailable)
        // The size is not announced, so it is counted while reading.
        let big = try await failure(chunks: [Self.png] + Array(repeating: Data(count: 1024 * 1024), count: 10))
        XCTAssertEqual(big, .tooLarge)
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
                    return items.flatMap { $0.images.compactMap(\.path) }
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
            ("repeated_web_open_1mb", String(repeating: "![a](https://h", count: 80_000) + ")", []),
            ("repeated_web_refused_1mb", String(repeating: "![a](https://u@h ", count: 70_000) + "\")", []),
            ("repeated_web_html_1mb", String(repeating: "<img src=https://h", count: 60_000) + ">", []),
            ("repeated_link_open", String(repeating: "[", count: 200_000) + String(repeating: "[![a](/x)](", count: 10_000),
             Array(repeating: "/x", count: 10_000)),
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

/// Answers a web picture's request with `chunks`, without announcing their size.
private final class WebImageStub: URLProtocol {
    private static let lock = NSLock()
    private static var chunks: [Data] = []
    private static var type = ""
    private static var status = 200
    private static var asked: [URLRequest] = []

    static var requests: [URLRequest] { lock.withLock { asked } }

    static func reset(chunks: [Data], type: String, status: Int = 200) {
        lock.withLock {
            (self.chunks, self.type, self.status, asked) = (chunks, type, status, [])
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (chunks, type, status) = Self.lock.withLock {
            Self.asked.append(request)
            return (Self.chunks, Self.type, Self.status)
        }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": type])
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
