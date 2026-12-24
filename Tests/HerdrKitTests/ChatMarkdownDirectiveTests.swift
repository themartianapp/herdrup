import XCTest
@testable import HerdrKit

final class ChatMarkdownDirectiveTests: XCTestCase {

    func testTitledCallout() {
        XCTAssertEqual(ChatMarkdown.blocks("""
        Before.

        :::warning Only some agents can sleep at first
        An agent only reports it after a restart.
        :::

        After.
        """), [
            .paragraph("Before."),
            .callout(kind: "warning", title: "Only some agents can sleep at first",
                     blocks: [.paragraph("An agent only reports it after a restart.")]),
            .paragraph("After."),
        ])
    }

    func testUntitledCalloutTakesTheCapitalizedName() {
        XCTAssertEqual(ChatMarkdown.blocks(":::tip\nUse it.\n:::"), [
            .callout(kind: "tip", title: "Tip", blocks: [.paragraph("Use it.")]),
        ])
        XCTAssertEqual(ChatMarkdown.blocks("  :::insight   \nx\n:::"), [
            .callout(kind: "insight", title: "Insight", blocks: [.paragraph("x")]),
        ])
    }

    func testNestedTabsWithMoreColons() {
        XCTAssertEqual(ChatMarkdown.blocks("""
        ::::tabs
        :::tab Linux
        On by default.
        :::
        :::tab macOS
        - needs access
        :::
        ::::
        """), [
            .section(title: nil, blocks: [
                .section(title: "Linux", blocks: [.paragraph("On by default.")]),
                .section(title: "macOS", blocks: [
                    .list(ordered: false, start: 1, items: [ChatMarkdownListItem(text: "needs access")]),
                ]),
            ]),
        ])
    }

    func testDirectiveLinesInsideACodeFenceStayCode() {
        XCTAssertEqual(ChatMarkdown.blocks("""
        ```markdown
        :::note Title
        body
        :::
        ```
        """), [
            .code(language: "markdown", ":::note Title\nbody\n:::"),
        ])
    }

    func testUnclosedOpenerClosesAtTheEnd() {
        XCTAssertEqual(ChatMarkdown.blocks(":::warning Careful\nStill streaming\nmore"), [
            .callout(kind: "warning", title: "Careful", blocks: [.paragraph("Still streaming\nmore")]),
        ])
        // An inner opener left open closes with the outer closer.
        XCTAssertEqual(ChatMarkdown.blocks("::::cards\n:::card A\none\n::::\nafter"), [
            .section(title: nil, blocks: [.section(title: "A", blocks: [.paragraph("one")])]),
            .paragraph("after"),
        ])
    }

    func testStrayCloserStaysAsText() {
        XCTAssertEqual(ChatMarkdown.blocks("one\n:::\ntwo"), [.paragraph("one\n:::\ntwo")])
        XCTAssertEqual(ChatMarkdown.blocks("Heading\n::::::::::\nBody"), [.paragraph("Heading\n::::::::::\nBody")])
        XCTAssertEqual(ChatMarkdown.blocks(":::note\nx\n::::\ny\n:::"), [
            .callout(kind: "note", title: "Note", blocks: [.paragraph("x\n::::\ny")]),
        ])
    }

    func testDirectiveInsideHTMLCommentStaysSuppressed() {
        let text = "<!--\n:::note\n![a](/tmp/a.png)\n:::\n-->"
        XCTAssertEqual(ChatMarkdown.blocks(text, parseImages: true), [.paragraph(text)])
    }

    func testDetailsAndUnknownNames() {
        XCTAssertEqual(ChatMarkdown.blocks(":::details\nhidden\n:::\n:::details Why\nbecause\n:::"), [
            .details(title: "Details", blocks: [.paragraph("hidden")]),
            .details(title: "Why", blocks: [.paragraph("because")]),
        ])
        XCTAssertEqual(ChatMarkdown.blocks(":::frobnicate Odd\nbody\n:::\n:::steps\n1. a\n:::"), [
            .section(title: "Odd", blocks: [.paragraph("body")]),
            .section(title: nil, blocks: [
                .list(ordered: true, start: 1, items: [ChatMarkdownListItem(text: "a", marker: "1.")]),
            ]),
        ])
    }

    func testBodyIsFullMarkdown() {
        XCTAssertEqual(ChatMarkdown.blocks("""
        :::important Read this
        - one
        - two

        | A | B |
        |---|---|
        | 1 | 2 |

        ```sh
        :::
        ```

        $$
        x
        $$
        :::
        """), [
            .callout(kind: "important", title: "Read this", blocks: [
                .list(ordered: false, start: 1, items: [
                    ChatMarkdownListItem(text: "one"), ChatMarkdownListItem(text: "two"),
                ]),
                .table(header: ["A", "B"], rows: [["1", "2"]]),
                .code(language: "sh", ":::"),
                .math("x"),
            ]),
        ])
    }

    func testImagesInsideADirectiveFollowParseImages() {
        let text = ":::note\n![chart](/tmp/chart.png)\n:::"
        XCTAssertEqual(ChatMarkdown.blocks(text, parseImages: true), [
            .callout(kind: "note", title: "Note", blocks: [.image(path: "/tmp/chart.png", alt: "chart")]),
        ])
        XCTAssertEqual(ChatMarkdown.blocks(text), [
            .callout(kind: "note", title: "Note", blocks: [.paragraph("![chart](/tmp/chart.png)")]),
        ])
    }

    func testTextWithoutDirectivesIsUnchanged() {
        for text in [
            "Plain prose with a ratio 1:::2 and a::b.",
            "::: not-a-name\nkeep",
            ":::Warning capitalized\nkeep",
            "    :::note indented code-like\nkeep",
            "- a\n- b\n\n> quote",
        ] {
            XCTAssertEqual(ChatMarkdown.blocks(text, parseDirectives: true),
                           ChatMarkdown.blocks(text, parseDirectives: false), text)
        }
        XCTAssertEqual(ChatMarkdown.blocks(":::note\nx\n:::", parseDirectives: false),
                       [.paragraph(":::note\nx\n:::")])
    }
}
