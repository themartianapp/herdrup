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

    func testUnclosedCommentMentionPlusLaterArrowDoesNotDisableDirectives() {
        // #1468: an unclosed `<!--` mention plus a later `-->` (in prose or diagram)
        // must not disable directives between them.
        let markdown = """
        Mention `<!--` in prose without closing it.

        :::note
        First callout.
        :::

        ```mermaid
        graph TD
        A --> B
        ```

        :::tip
        Second callout.
        :::

        Closing arrow --> in trailing prose.
        """
        XCTAssertEqual(ChatMarkdown.blocks(markdown), [
            .paragraph("Mention `<!--` in prose without closing it."),
            .callout(kind: "note", title: "Note", blocks: [.paragraph("First callout.")]),
            .diagram(kind: "mermaid", source: "graph TD\nA --> B"),
            .callout(kind: "tip", title: "Tip", blocks: [.paragraph("Second callout.")]),
            .paragraph("Closing arrow --> in trailing prose."),
        ])
    }

    func testSeededPropertyDirectivesOutsideRealCommentsAreNeverLost() {
        // #1468: seeded property test over 300 boundary inputs verifying that directives
        // standing outside real multi-line HTML comments are never dropped, while
        // directives inside real multi-line comments remain hidden.
        struct SplitMix64 {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E3779B97F4A7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                return z ^ (z >> 31)
            }
            mutating func pick<T>(_ items: [T]) -> T {
                items[Int(next() % UInt64(items.count))]
            }
        }

        let openMentions = [
            "Use `<!--` to open a comment.",
            "Inline <!-- mention in prose",
            "    <!-- indented four spaces",
            "> <!-- quoted mention",
            "<!-- single-line closed -->",
            "Start with ``<!--`` backticks",
            "Prefix <!-- mid-line",
        ]
        let closeMentions = [
            "Close with `-->` in prose.",
            "Arrow A --> B in text",
            "```mermaid\ngraph LR\nA --> B\n```",
            "```text\n-->\n```",
            "Trailing -->",
            "<!-- closed -->",
        ]
        let realComments = [
            "<!--\n:::warning HiddenA\nsecret\n:::\n-->",
            "  <!-- start\n:::tip HiddenB\nsecret\n:::\nend -->",
            "<!-- comment\nline two\n-->",
        ]
        let kinds = ["note", "tip", "important", "warning", "caution", "insight"]

        var rng = SplitMix64(state: 0x1468_C0DE_5EED)
        for seedIndex in 0..<300 {
            var segments: [String] = []
            var expectedTitles: [String] = []
            let count = 3 + Int(rng.next() % 5)
            for slot in 0..<count {
                switch rng.next() % 5 {
                case 0:
                    segments.append(rng.pick(openMentions))
                case 1:
                    segments.append(rng.pick(closeMentions))
                case 2:
                    segments.append(rng.pick(realComments))
                default:
                    let kind = rng.pick(kinds)
                    let title = "Visible-\(seedIndex)-\(slot)"
                    expectedTitles.append(title)
                    segments.append(":::\(kind) \(title)\nBody \(seedIndex)-\(slot).\n:::")
                }
            }
            // Guarantee at least one visible directive with a surrounding mention/closer.
            let anchorTitle = "Anchor-\(seedIndex)"
            expectedTitles.append(anchorTitle)
            segments.insert(rng.pick(openMentions), at: 0)
            segments.append(":::note \(anchorTitle)\nMust survive.\n:::")
            segments.append(rng.pick(closeMentions))

            let doc = segments.joined(separator: "\n\n")
            let blocks = ChatMarkdown.blocks(doc)
            let foundTitles: [String] = blocks.compactMap { block in
                if case .callout(_, let title, _) = block { return title }
                return nil
            }
            for title in expectedTitles {
                XCTAssertTrue(
                    foundTitles.contains(title),
                    "Seed \(seedIndex): lost directive '\(title)' in:\n\(doc)"
                )
            }
            XCTAssertFalse(
                foundTitles.contains("HiddenA") || foundTitles.contains("HiddenB"),
                "Seed \(seedIndex): directive inside real HTML comment leaked in:\n\(doc)"
            )
        }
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

    func testACommentHidesAnUnbalancedFenceAndNothingAfterIt() {
        let blocks = ChatMarkdown.blocks("<!--\n```\n:::note Hidden\nx\n:::\n-->\n:::tip Visible\nshown\n:::")
        let titles = blocks.compactMap { block -> String? in
            if case .callout(_, let title, _) = block { return title }
            return nil
        }
        XCTAssertEqual(titles, ["Visible"])
    }
}
