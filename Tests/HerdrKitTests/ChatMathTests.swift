import XCTest
@testable import HerdrKit

final class ChatMathTests: XCTestCase {

    private func spans(_ text: String) -> [ChatMathSpan] {
        ChatMath.segments(text).compactMap { if case .math(let span) = $0 { span } else { nil } }
    }

    // MARK: - Targeted

    /// The owner's reply (2026-12-12) that showed raw LaTeX in Chat.
    func testTheOwnersSentenceIsOneInlineFormula() {
        let formula = #"\text{CF} = \frac{\text{equivalent hours}}{8{,}760} = \frac{\text{yearly MWh}}{\text{MW} \times 8{,}760}"#
        let sentence = "(since $\(formula)$):"
        XCTAssertEqual(ChatMath.segments(sentence), [
            .text("(since "),
            .math(ChatMathSpan(source: formula, display: false, raw: "$\(formula)$")),
            .text("):"),
        ])
    }

    func testEveryDelimiter() {
        XCTAssertEqual(spans(#"a \(x^2\) b"#), [ChatMathSpan(source: "x^2", display: false, raw: #"\(x^2\)"#)])
        XCTAssertEqual(spans(#"a \[ \int f \] b"#), [ChatMathSpan(source: #"\int f"#, display: true, raw: #"\[ \int f \]"#)])
        XCTAssertEqual(spans("a $$E = mc^2$$ b"), [ChatMathSpan(source: "E = mc^2", display: true, raw: "$$E = mc^2$$")])
        XCTAssertEqual(spans("a $x$ and $y$."), [
            ChatMathSpan(source: "x", display: false, raw: "$x$"),
            ChatMathSpan(source: "y", display: false, raw: "$y$"),
        ])
    }

    func testPricesAndShellVariablesStayProse() {
        for text in [
            "$5 and $10", "It costs $3.50.", "Between $5 and $10 per MWh.", "echo $HOME", "$HOME and $PATH",
            "export PATH=$HOME/bin:$PATH", "$USER:$GROUP",
            "cp $dir/$file $out", #"{"$ref": 1, "$id": 2}"#, "$foo$bar", "${HOME}/${dir}", "$a:$b", "$1$file",
            "$my_var_1$x", "$ab_cd$ef", "$foo_1$bar", "$x+1$s", "$_a$b",
            "$5-$10", "a $ b $ c", "$x $", "$ x$", "$x$5 total", #"\$x$"#, "US$20 or $30", "$1,200 vs $1,500",
        ] {
            XCTAssertEqual(ChatMath.segments(text), [.text(text)], text)
        }
    }

    /// Markdown escapes brackets and parentheses with the same backslash: prose between them
    /// stays prose, TeX between them is a formula.
    func testMarkdownEscapedBracketsAroundProseStayProse() {
        for text in [
            #"See note \[1\] below."#, #"\[WIP\] fix the build"#, #"- \[x\] done"#, #"\[see above\]"#,
            #"a \(optional\) flag"#, #"\(2\) items"#, #"\[1, 2\] and \(e.g. this\)"#,
            #"Status: \[OK\]"#, #"\[AI\] summary"#, #"\[EN\]"#, #"\[v2\] notes"#, #"\[1a\]"#,
            #"\[TL;DR\]"#, #"\(e.g.\)"#, #"\(i.e.\)"#, #"\[xy\]"#,
            #"\(cf.\)"#, #"\(vs.\)"#, #"\(Dr.\)"#, #"\(p. 4\)"#, #"\(Eq. 3\)"#, #"\(No. 5\)"#,
            #"\(e. g.\)"#, #"\(v.2\)"#,
        ] {
            XCTAssertEqual(ChatMath.segments(text), [.text(text)], text)
        }
        XCTAssertEqual(spans(#"\[1\] then \[x^2\]"#).map(\.source), ["x^2"])
        for (text, source) in [
            (#"for \(x\) here"#, "x"), (#"\(n - 1\)"#, "n - 1"), (#"\(\alpha\)"#, #"\alpha"#),
            (#"\(f(x)\)"#, "f(x)"), (#"\[a = b\]"#, "a = b"), (#"\(α\)"#, "α"),
            (#"the array has \(2n\) elements"#, "2n"), (#"\(xy\)"#, "xy"), (#"\(n!\)"#, "n!"),
            (#"\(dx\)"#, "dx"), (#"\(i, j\)"#, "i, j"), (#"\(3x\)"#, "3x"),
            (#"where \(x.\)"#, "x."), (#"\(a, b.\)"#, "a, b."),
        ] {
            XCTAssertEqual(spans(text).map(\.source), [source], text)
        }
    }

    /// The desktop chat's rule for a closing `$` directly before a lowercase letter.
    func testMathDirectlyFollowedByALowercaseSuffixStillCloses() {
        for (text, source) in [
            ("the $n$th term", "n"), ("on the $x$-axis", "x"), (#"two $\alpha$s"#, #"\alpha"#),
            ("all $f(x)$s", "f(x)"), ("the $v_{i}$th", "v_{i}"), ("$x^{2}$s", "x^{2}"),
            ("the $x_i$s", "x_i"), ("the $x_1$s", "x_1"), ("the $x^2$s", "x^2"), ("the $a_n$th", "a_n"),
            ("all $P_1$s", "P_1"), (#"the $\sum_k$s"#, #"\sum_k"#),
        ] {
            XCTAssertEqual(spans(text).map(\.source), [source], text)
        }
    }

    /// The owner's formula is about 269 pt wide at 16 pt: at 24 pt (403 pt) it no longer fits a
    /// 368 pt column, nor a 72 pt table cell at any readable size, so it is drawn smaller.
    func testAnInlineFormulaWiderThanItsTextIsDrawnSmallerToFit() {
        XCTAssertEqual(ChatMath.inlineFontSize(16, width: 269, maxWidth: 368), 16, "it fits: unchanged")
        XCTAssertEqual(ChatMath.inlineFontSize(16, width: 368, maxWidth: 368), 16, "exactly fits: unchanged")
        let column = ChatMath.inlineFontSize(24, width: 403.5, maxWidth: 368)
        XCTAssertEqual(column, 21.75)
        XCTAssertLessThanOrEqual(403.5 * column / 24, 368)
        // A paragraph cannot scroll: a formula far too wide still shrinks to fit its column.
        XCTAssertEqual(ChatMath.inlineFontSize(16, width: 700, maxWidth: 330), 7.5)
        // A table cell can (its table widens the column and scrolls): never below the readable
        // floor, 70% of the text size.
        let floor = ChatMath.minimumInlineFontSize(14.5)
        XCTAssertEqual(floor, 10.25)
        XCTAssertEqual(ChatMath.inlineFontSize(14.5, width: 244, maxWidth: 72, minimum: floor), 10.25)
        XCTAssertEqual(ChatMath.inlineFontSize(16, width: 400, maxWidth: 360, minimum: 11.25), 14.25, "above the floor: fitted")
        XCTAssertEqual(ChatMath.inlineFontSize(16, width: 269, maxWidth: 0), 16, "no width measured yet")
    }

    func testThousandsCommaIdiomKeepsTheDigitsTogether() {
        XCTAssertEqual(ChatMath.typesetSource(#"\frac{a}{8{,}760}"#), #"\frac{a}{8\mathord{,}760}"#)
        XCTAssertEqual(ChatMath.typesetSource("f(a, b)"), "f(a, b)")
    }

    func testEscapedDollarIsLiteral() {
        XCTAssertEqual(spans(#"\$5 and $x$"#), [ChatMathSpan(source: "x", display: false, raw: "$x$")])
        XCTAssertEqual(spans(#"$a \$ b$"#), [ChatMathSpan(source: #"a \$ b"#, display: false, raw: #"$a \$ b$"#)])
    }

    func testCodeSpansAreNeverMath() {
        XCTAssertEqual(ChatMath.segments("run `echo $x$` now"), [.text("run `echo $x$` now")])
        XCTAssertEqual(ChatMath.segments("``a `$x$` b``"), [.text("``a `$x$` b``")])
        // A formula that would swallow a code span is not one.
        XCTAssertEqual(ChatMath.segments("$a `b$` c$"), [.text("$a `b$` c$")])
        // An unclosed backtick is a literal one.
        XCTAssertEqual(spans("a ` $x$"), [ChatMathSpan(source: "x", display: false, raw: "$x$")])
    }

    /// A reply still streaming: nothing turns into math until its delimiter closes.
    func testUnclosedDelimitersStayText() {
        for text in ["costs $x + y", "so $\\frac{a}{b", "$$\\int_0^1", #"\(a + b"#, #"\[x"#, "$$", "$"] {
            XCTAssertEqual(ChatMath.segments(text), [.text(text)], text)
        }
        XCTAssertEqual(spans("so $\\frac{a}{b}$"), [ChatMathSpan(source: "\\frac{a}{b}", display: false, raw: "$\\frac{a}{b}$")])
    }

    func testAFormulaDoesNotCrossABlankLine() {
        XCTAssertEqual(ChatMath.segments("$a\n\nb$"), [.text("$a\n\nb$")])
        XCTAssertEqual(spans("$a\nb$"), [ChatMathSpan(source: "a\nb", display: false, raw: "$a\nb$")])
    }

    func testProtectedReplacesEachFormulaWithOnePlaceholder() throws {
        let p = try XCTUnwrap(ChatMath.protected("a $x$ b \u{E000} \\(y\\)"))
        XCTAssertEqual(p.text, "a \u{E000} b \u{FFFD} \u{E000}")
        XCTAssertEqual(p.spans.map(\.source), ["x", "y"])
        XCTAssertNil(ChatMath.protected("$5 and $10"))
    }

    // MARK: - Blocks

    func testDisplayFormulaIsItsOwnBlock() {
        XCTAssertEqual(ChatMarkdown.blocks("Before.\n$$\n\\text{CF} = \\frac{E}{P}\n$$\nAfter."), [
            .paragraph("Before."), .math("\\text{CF} = \\frac{E}{P}"), .paragraph("After."),
        ])
        XCTAssertEqual(ChatMarkdown.blocks("\\[ a^2 + b^2 \\]"), [.math("a^2 + b^2")])
        XCTAssertEqual(ChatMarkdown.blocks("$$x = 1$$"), [.math("x = 1")])
        XCTAssertEqual(ChatMarkdown.blocks("\\[\na\nb\n\\]"), [.math("a\nb")])
    }

    func testOpenDisplayFormulaStaysParagraph() {
        XCTAssertEqual(ChatMarkdown.blocks("$$\nx = "), [.paragraph("$$\nx =")])
        XCTAssertEqual(ChatMarkdown.blocks("$$\nx\n\n$$"), [.paragraph("$$\nx"), .paragraph("$$")])
        XCTAssertEqual(ChatMarkdown.blocks("$$a$$ and $$b$$"), [.paragraph("$$a$$ and $$b$$")])
        XCTAssertEqual(ChatMarkdown.blocks("```\n$$\nx\n$$\n```"), [.code(language: nil, "$$\nx\n$$")])
        XCTAssertEqual(ChatMarkdown.blocks("$$\nx\n$$", parseMath: false), [.paragraph("$$\nx\n$$")])
    }

    func testFormulasInTableCellsAndListItemsStayInTheirText() {
        let blocks = ChatMarkdown.blocks("| Site | CF |\n|---|---|\n| North | $\\frac{1}{2}$ |\n\n- item $x^2$")
        XCTAssertEqual(blocks, [
            .table(header: ["Site", "CF"], rows: [["North", "$\\frac{1}{2}$"]]),
            .list(ordered: false, start: 1, items: [ChatMarkdownListItem(text: "item $x^2$")]),
        ])
        XCTAssertEqual(spans("$\\frac{1}{2}$").map(\.source), ["\\frac{1}{2}"])
        XCTAssertEqual(spans("item $x^2$").map(\.source), ["x^2"])
    }

    // MARK: - Generated (owner rule: a seeded fuzz test for every new parser)

    /// Numerical Recipes LCG: deterministic across platforms, unlike `SystemRandomNumberGenerator`.
    private struct LCG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
    }

    private static let atoms = [
        "$", "$", "$$", "\\$", "`", "``", "1", "5", "0.5", " ", " ", "\n", "\\(", "\\)", "\\[", "\\]", "\\",
        "x", "a+b", "\\frac{1}{2}", "HOME", ".", ",", "é", "🙂", "\u{E000}", "{", "}", "^", "_",
    ]

    /// Any mix of delimiters: never traps, joins back to the input, and every formula has a
    /// non-blank source and starts with a delimiter.
    func testGeneratedTextRoundTrips() {
        var rng = LCG(state: 0x6D61_7468)
        for _ in 0..<400 {
            let text = (0..<Int.random(in: 0...24, using: &rng)).map { _ in Self.atoms.randomElement(using: &rng)! }.joined()
            let segments = ChatMath.segments(text)
            XCTAssertEqual(segments.map(\.raw).joined(), text, text)
            for case .math(let span) in segments {
                XCTAssertFalse(span.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text)
                XCTAssertTrue(["$", "\\(", "\\["].contains { span.raw.hasPrefix($0) }, text)
                XCTAssertTrue(span.raw.contains(span.source), text)
            }
            for (a, b) in zip(segments, segments.dropFirst()) {
                if case .text = a, case .text = b { XCTFail("adjacent text segments in \(text.debugDescription)") }
            }
        }
    }

    /// Code spans placed among delimiters come out whole, inside prose.
    func testGeneratedCodeSpansAreUntouched() {
        var rng = LCG(state: 0x636F_6465)
        let filler = Self.atoms.filter { !$0.contains("`") && $0 != "\\" }
        let codes = ["`$x$`", "`echo $HOME`", "`\\(a\\)`", "`$$y$$`", "`a $ b`", "`\\$5`"]
        for _ in 0..<300 {
            var pieces: [String] = []
            var placed: [String] = []
            for _ in 0..<Int.random(in: 1...16, using: &rng) {
                if Int.random(in: 0..<4, using: &rng) == 0 {
                    let code = codes.randomElement(using: &rng)!
                    pieces.append(" \(code) ")
                    placed.append(code)
                } else {
                    pieces.append(filler.randomElement(using: &rng)!)
                }
            }
            let text = pieces.joined()
            let segments = ChatMath.segments(text)
            XCTAssertEqual(segments.map(\.raw).joined(), text, text)
            let prose = segments.compactMap { if case .text(let t) = $0 { t } else { nil } }
            let found = prose.reduce(0) { $0 + $1.components(separatedBy: " `").count - 1 }
            XCTAssertEqual(found, placed.count, "a code span was split or taken into math: \(text.debugDescription)")
            for code in Set(placed) {
                let inProse = prose.reduce(0) { $0 + $1.components(separatedBy: code).count - 1 }
                XCTAssertGreaterThanOrEqual(inProse, placed.filter { $0 == code }.count, text)
            }
        }
    }

    /// Prose about prices and shell variables never turns into math.
    func testGeneratedCurrencyProseHasNoMath() {
        var rng = LCG(state: 0x2435)
        let words = [
            "$5", "$10", "$3.50", "$1,200", "$0.99", "US$20", "($5)", "$5-$10", "$5/$10", "$HOME", "$PATH", "$USER",
            "costs", "and", "or", "between", "per", "MWh", "the", "price", "is", "from", "to", "\\$", "\\$7", "about",
            "$", "100%", "x",
        ]
        for _ in 0..<300 {
            let text = (0..<Int.random(in: 1...14, using: &rng)).map { _ in words.randomElement(using: &rng)! }
                .joined(separator: Bool.random(using: &rng) ? " " : "\n")
            XCTAssertEqual(ChatMath.segments(text), [.text(text)], text)
        }
    }

    /// Formulas set among prices, shell variables and escaped dollars are each found whole,
    /// in order, and nothing else is.
    func testGeneratedFormulasAmongPricesAreFound() {
        var rng = LCG(state: 0x666F_726D)
        let words = ["$5", "$10", "$3.50", "($5)", "$5-$10", "$HOME", "$PATH", "costs", "and", "per", "MWh", "\\$", "\\$7", "$", "x"]
        let formulas = ["$\\frac{a}{b}$", "$x^2$", "$\\text{CF} = \\frac{h}{8{,}760}$", "\\(\\alpha\\)", "$$E=mc^2$$", "\\[\\sum_i x_i\\]"]
        for _ in 0..<300 {
            var pieces: [String] = []
            var placed: [String] = []
            for _ in 0..<Int.random(in: 1...14, using: &rng) {
                if Int.random(in: 0..<3, using: &rng) == 0 {
                    let formula = formulas.randomElement(using: &rng)!
                    pieces.append(formula)
                    placed.append(formula)
                } else {
                    pieces.append(words.randomElement(using: &rng)!)
                }
            }
            let text = pieces.joined(separator: Bool.random(using: &rng) ? " " : "\n")
            let segments = ChatMath.segments(text)
            XCTAssertEqual(segments.map(\.raw).joined(), text, text)
            let found = segments.compactMap { if case .math(let span) = $0 { span.raw } else { nil } }
            XCTAssertEqual(found, placed, text)
        }
    }
}
