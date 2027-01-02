import Foundation

/// The block structure of an omp reply, for the Chat view to lay out natively: paragraphs,
/// headings, lists, fenced code, GitHub tables, quotes and rules. Inline styling (bold,
/// italic, inline code, links) stays in each block's text for the view to render; only the
/// block split — the part with real logic — lives here, where it is unit-tested on Linux.
public indirect enum ChatMarkdownBlock: Equatable, Sendable {
    case paragraph(String)
    case heading(level: Int, String)
    /// Items keep their own inline markdown. `start` is the first number of an ordered list.
    case list(ordered: Bool, start: Int, items: [ChatMarkdownListItem])
    case code(language: String?, String)
    /// A CLOSED fence whose language is a diagram the app draws: `mermaid`, or `svg` (an
    /// ```svg fence, or an ```xml fence whose document is an `<svg>`).
    /// While the closing fence has not arrived (a reply still streaming) it stays `.code`,
    /// so a half-written diagram is never sent to the renderer.
    case diagram(kind: String, source: String)
    /// A display formula: `$$…$$` or `\[…\]` on lines of its own (`ChatMath.displayBlock`),
    /// its LaTeX. Only a CLOSED one: while the closing delimiter has not arrived it stays
    /// paragraph text. Inline formulas stay in their block's text (`ChatMath.segments`).
    case math(String)
    /// A local raster image referenced in an assistant reply (`![alt](/path)` or
    /// `<img src="/path">`), normalized via `ChatReplyImage.normalizeLocalImagePath`.
    /// Emitted only when `ChatMarkdown.blocks(_:parseImages:)` is called with `parseImages: true`.
    case image(path: String, alt: String)
    /// The same with an `https` address (`ChatWebImage.Address`).
    case webImage(ChatWebImage.Address, alt: String)
    case table(header: [String], rows: [[String]])
    case quote(String)
    case rule
    /// A `:::note` / `:::tip` / `:::important` / `:::warning` / `:::caution` / `:::insight`
    /// directive: `kind` is the name, `title` the opener's title or the capitalized name.
    case callout(kind: String, title: String, blocks: [ChatMarkdownBlock])
    /// A `:::details` directive, collapsed by default; `title` defaults to "Details".
    case details(title: String, blocks: [ChatMarkdownBlock])
    /// Any other directive (`tabs`/`tab`, `columns`/`column`, `cards`/`card`, unknown names,
    /// or a `chart`/`stats`/`steps`/`tree` fallback): its optional title as a bold line, then its body.
    case section(title: String?, blocks: [ChatMarkdownBlock])
    /// A closed, validated `:::chart` directive (SPEC-charts.md).
    case chart(ChatChartModel)
    /// A `:::stats` directive: a row of facts (`value · label` or `before → after · label`).
    case stats(title: String?, items: [ChatStatItem])
    /// A `:::steps` directive: a checklist with status icons (`✓`, `✗`, `○`).
    case steps(title: String?, items: [ChatStepItem])
    /// A `:::tree` directive: a nested file/directory tree.
    case tree(title: String?, items: [ChatTreeItem])
}

public struct ChatMarkdownListItem: Equatable, Sendable {
    public let text: String
    /// Nesting depth, 0 for a top-level item (two spaces or a tab per level).
    public let depth: Int
    /// `- [x]` / `- [ ]` task items.
    public let checked: Bool?
    /// Resolved display marker (`"•"`, `"1."`, `"6."`, …), computed once during block parsing so
    /// every view renders the item directly without duplicating run-restart bookkeeping.
    public let marker: String
    /// Validated images extracted from this list item when `parseImages: true`.
    public let images: [ChatReplyImage.Reference]

    public init(
        text: String,
        depth: Int = 0,
        checked: Bool? = nil,
        marker: String = "•",
        images: [ChatReplyImage.Reference] = []
    ) {
        self.text = text
        self.depth = depth
        self.checked = checked
        self.marker = marker
        self.images = images
    }
}

public enum ChatMarkdown {
    /// `parseMath: false` leaves display formulas as paragraph text (Gram, which does not
    /// draw them). `parseImages: true` extracts validated local image references (`![alt](/path)`
    /// and `<img src="/path">`) in paragraphs, list items, and blockquotes — enabled ONLY for
    /// assistant replies. Headings and tables keep their text verbatim. `parseDirectives: false`
    /// leaves `:::name` block directives as text (Gram).
    public static func blocks(
        _ markdown: String,
        parseFences: Bool = true,
        parseMath: Bool = true,
        parseImages: Bool = false,
        parseDirectives: Bool = true
    ) -> [ChatMarkdownBlock] {
        if parseDirectives, markdown.contains(":::"),
           let tree = directiveTree(markdown, parseFences: parseFences, parseMath: parseMath) {
            return directiveBlocks(tree, parseFences: parseFences, parseMath: parseMath, parseImages: parseImages)
        }
        return flatBlocks(markdown, parseFences: parseFences, parseMath: parseMath, parseImages: parseImages)
    }

    // MARK: - Block directives

    /// The callout names; any other directive name is a plain `.section`.
    public static let calloutKinds: Set<String> = ["note", "tip", "important", "warning", "caution", "insight"]

    private final class DirectiveNode {
        let name: String
        let title: String?
        let colons: Int
        var closed: Bool = false
        var items: [DirectiveItem] = []
        init(name: String, title: String?, colons: Int) {
            self.name = name
            self.title = title
            self.colons = colons
        }
    }

    private enum DirectiveItem {
        case text([String])
        case node(DirectiveNode)
    }

    /// The directive structure of `markdown` in one pass, or nil when it has no directive line
    /// (so plain text keeps the exact flat parse). Lines inside fenced code, display math and
    /// closed HTML comments are never directives; an opener without its closer closes at the
    /// end of the text, and a closer without a matching opener stays as plain text.
    private static func directiveTree(_ markdown: String, parseFences: Bool, parseMath: Bool) -> DirectiveNode? {
        let lines = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        let lastCommentCloseLine = lines.lastIndex(where: containsUnquotedCommentClose)
        var inHTMLComment = false
        let root = DirectiveNode(name: "", title: nil, colons: 0)
        var stack = [root]
        var run: [String] = []
        var sawDirective = false
        var fence: String?

        func updateCommentState(for line: String, nextLineIndex: Int) {
            let hasLaterClose = lastCommentCloseLine.map { nextLineIndex <= $0 } ?? false
            if inHTMLComment {
                guard let closeEnd = firstUnquotedCommentCloseEnd(in: line) else { return }
                inHTMLComment = false
                if hasLaterClose, hasUnclosedCommentOpen(in: line[closeEnd...]) {
                    inHTMLComment = true
                }
            } else if hasLaterClose, startsUnclosedHTMLCommentBlock(line) {
                inHTMLComment = true
            }
        }

        func flushRun() {
            guard !run.isEmpty else { return }
            stack[stack.count - 1].items.append(.text(run))
            run = []
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                run.append(line)
                if trimmed.hasPrefix(open) { fence = nil }
                i += 1
                continue
            }
            if inHTMLComment {
                run.append(line)
                updateCommentState(for: line, nextLineIndex: i + 1)
                i += 1
                continue
            }
            if parseFences, trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(3))
                run.append(line)
                i += 1
                continue
            }
            if parseMath, trimmed.hasPrefix("$$") || trimmed.hasPrefix("\\["),
               let (_, next) = ChatMath.displayBlock(lines, at: i) {
                run.append(contentsOf: lines[i..<next])
                i = next
                continue
            }
            if let colons = directiveCloser(line),
               let index = stack.lastIndex(where: { $0.colons == colons }), index > 0 {
                sawDirective = true
                flushRun()
                stack[index].closed = true
                stack.removeSubrange(index...)
                i += 1
                continue
            }
            if let opener = directiveOpener(line) {
                sawDirective = true
                flushRun()
                let node = DirectiveNode(name: opener.name, title: opener.title, colons: opener.colons)
                stack[stack.count - 1].items.append(.node(node))
                stack.append(node)
                i += 1
                continue
            }
            run.append(line)
            updateCommentState(for: line, nextLineIndex: i + 1)
            i += 1
        }
        guard sawDirective else { return nil }
        flushRun()
        return root
    }

    /// Whether `body` is one list with a web picture in an item.
    private static func holdsWebImage(_ body: [ChatMarkdownBlock]) -> Bool {
        guard body.count == 1, case .list(_, _, let items) = body[0] else { return false }
        return items.contains { $0.images.contains { $0.path == nil } }
    }

    private static func directiveBlocks(
        _ node: DirectiveNode, parseFences: Bool, parseMath: Bool, parseImages: Bool
    ) -> [ChatMarkdownBlock] {
        var blocks: [ChatMarkdownBlock] = []
        for item in node.items {
            switch item {
            case .text(let lines):
                blocks += flatBlocks(lines.joined(separator: "\n"),
                                     parseFences: parseFences, parseMath: parseMath, parseImages: parseImages)
            case .node(let child):
                let body = directiveBlocks(child, parseFences: parseFences, parseMath: parseMath, parseImages: parseImages)
                if calloutKinds.contains(child.name) {
                    blocks.append(.callout(kind: child.name, title: child.title ?? child.name.capitalized, blocks: body))
                } else if child.name == "details" {
                    blocks.append(.details(title: child.title ?? "Details", blocks: body))
                } else if child.name == "chart" {
                    if child.closed, let parsed = ChatChartParser.parseChart(title: child.title, body: body) {
                        blocks.append(contentsOf: parsed.leading)
                        blocks.append(.chart(parsed.chart))
                        blocks.append(contentsOf: parsed.trailing)
                    } else {
                        blocks.append(.section(title: child.title, blocks: body))
                    }
                } else if holdsWebImage(body) {
                    // The blocks below draw an item's text only, and would lose its picture.
                    blocks.append(.section(title: child.title, blocks: body))
                } else if child.name == "stats", let items = ChatChartParser.parseStats(body: body) {
                    blocks.append(.stats(title: child.title, items: items))
                } else if child.name == "steps", let items = ChatChartParser.parseSteps(body: body) {
                    blocks.append(.steps(title: child.title, items: items))
                } else if child.name == "tree", let items = ChatChartParser.parseTree(body: body) {
                    blocks.append(.tree(title: child.title, items: items))
                } else {
                    blocks.append(.section(title: child.title, blocks: body))
                }
            }
        }
        return blocks
    }

    /// CommonMark type-2 HTML comment block opener: 0–3 leading spaces, `<!--`, and still
    /// unclosed at the end of the line. Inline prose or backtick mentions of `<!--` never
    /// open a multi-line comment block (#1468).
    private static func startsUnclosedHTMLCommentBlock(_ line: String) -> Bool {
        let indent = line.prefix { $0 == " " }.count
        guard indent <= 3 else { return false }
        let afterIndent = line.dropFirst(indent)
        guard afterIndent.hasPrefix("<!--") else { return false }
        return hasUnclosedCommentOpen(in: afterIndent)
    }

    private static func hasUnclosedCommentOpen(in slice: Substring) -> Bool {
        var rest = slice
        while let openRange = rest.range(of: "<!--") {
            let afterOpen = rest[openRange.upperBound...]
            if let closeRange = afterOpen.range(of: "-->") {
                rest = afterOpen[closeRange.upperBound...]
            } else {
                return true
            }
        }
        return false
    }

    private static func containsUnquotedCommentClose(_ line: String) -> Bool {
        firstUnquotedCommentCloseEnd(in: line) != nil
    }

    /// End index of the first `-->` outside inline backtick code spans, or nil if none.
    private static func firstUnquotedCommentCloseEnd(in line: String) -> String.Index? {
        guard line.contains("-->") else { return nil }
        var idx = line.startIndex
        while idx < line.endIndex {
            if line[idx] == "`" {
                var ticks = 0
                var scan = idx
                while scan < line.endIndex, line[scan] == "`" {
                    ticks += 1
                    scan = line.index(after: scan)
                }
                let closer = String(repeating: "`", count: ticks)
                if let closeRange = line[scan...].range(of: closer) {
                    idx = closeRange.upperBound
                    continue
                }
                idx = scan
                continue
            }
            if line[idx...].hasPrefix("-->") {
                return line.index(idx, offsetBy: 3)
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    /// Up to three spaces, then at least three colons.
    private static func directiveColons(_ line: String) -> (colons: Int, rest: Substring)? {
        let indent = line.prefix { $0 == " " }.count
        guard indent <= 3 else { return nil }
        let afterIndent = line.dropFirst(indent)
        let colons = afterIndent.prefix { $0 == ":" }.count
        guard colons >= 3 else { return nil }
        return (colons, afterIndent.dropFirst(colons))
    }

    /// `^ {0,3}(:{3,})([a-z]+)(?:[ \t]+(.*))?$`; an empty title is no title.
    private static func directiveOpener(_ line: String) -> (colons: Int, name: String, title: String?)? {
        guard let (colons, rest) = directiveColons(line) else { return nil }
        let name = rest.prefix { ("a"..."z").contains($0) }
        guard !name.isEmpty else { return nil }
        let after = rest.dropFirst(name.count)
        guard after.isEmpty || after.first == " " || after.first == "\t" else { return nil }
        let title = after.trimmingCharacters(in: .whitespaces)
        return (colons, String(name), title.isEmpty ? nil : title)
    }

    /// A line of only colons (three or more; trailing spaces allowed): their count.
    private static func directiveCloser(_ line: String) -> Int? {
        guard let (colons, rest) = directiveColons(line),
              rest.allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
        return colons
    }

    private static func flatBlocks(
        _ markdown: String,
        parseFences: Bool,
        parseMath: Bool,
        parseImages: Bool
    ) -> [ChatMarkdownBlock] {
        let lines = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        let lastCommentCloseLine: Int? = parseImages ? lines.lastIndex(where: { $0.contains("-->") }) : nil
        var inHTMLComment = false
        var blocks: [ChatMarkdownBlock] = []
        var paragraph: [String] = []
        var i = 0

        func hasLaterCommentClose(from nextLineIndex: Int) -> Bool {
            lastCommentCloseLine.map { nextLineIndex <= $0 } ?? false
        }

        func updateCommentState(for line: String, nextLineIndex: Int) {
            guard parseImages else { return }
            let hasLaterClose = hasLaterCommentClose(from: nextLineIndex)
            var rest = line[...]
            while !rest.isEmpty {
                if inHTMLComment {
                    guard let closeRange = rest.range(of: "-->") else { return }
                    inHTMLComment = false
                    rest = rest[closeRange.upperBound...]
                } else {
                    guard let openRange = rest.range(of: "<!--") else { return }
                    let afterOpen = rest[openRange.upperBound...]
                    if let closeRange = afterOpen.range(of: "-->") {
                        rest = afterOpen[closeRange.upperBound...]
                    } else {
                        if hasLaterClose {
                            inHTMLComment = true
                        }
                        return
                    }
                }
            }
        }

        func flushParagraph(at lineIndex: Int) {
            guard !paragraph.isEmpty else { return }
            let joined = paragraph.joined(separator: "\n")
            paragraph = []
            if parseImages {
                blocks.append(contentsOf: ChatReplyImage.splitParagraph(
                    joined,
                    inHTMLComment: &inHTMLComment,
                    hasLaterCommentClose: hasLaterCommentClose(from: lineIndex)
                ))
            } else {
                blocks.append(.paragraph(joined))
            }
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                flushParagraph(at: i)
                i += 1
                continue
            }

            if parseFences, trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushParagraph(at: i)
                let fence = String(trimmed.prefix(3))
                let language = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(lines[i])
                    i += 1
                }
                let closed = i < lines.count
                i += 1
                let source = code.joined(separator: "\n")
                if closed, let kind = diagramKind(language, source: source) {
                    blocks.append(.diagram(kind: kind, source: source))
                } else {
                    blocks.append(.code(language: language.isEmpty ? nil : language, source))
                }
                continue
            }

            if parseMath, let (source, next) = ChatMath.displayBlock(lines, at: i) {
                flushParagraph(at: i)
                blocks.append(.math(source))
                i = next
                continue
            }

            if isRule(trimmed) {
                flushParagraph(at: i)
                updateCommentState(for: trimmed, nextLineIndex: i + 1)
                blocks.append(.rule)
                i += 1
                continue
            }

            if let (level, text) = heading(trimmed) {
                flushParagraph(at: i)
                updateCommentState(for: trimmed, nextLineIndex: i + 1)
                blocks.append(.heading(level: level, text))
                i += 1
                continue
            }

            if let header = tableHeader(trimmed, separator: i + 1 < lines.count ? lines[i + 1] : nil) {
                flushParagraph(at: i)
                updateCommentState(for: trimmed, nextLineIndex: i + 1)
                var rows: [[String]] = []
                i += 2
                while i < lines.count {
                    let row = lines[i].trimmingCharacters(in: .whitespaces)
                    guard !row.isEmpty, hasPipe(row) else { break }
                    updateCommentState(for: row, nextLineIndex: i + 1)
                    var cells = cells(row)
                    // Pad or cut to the header's width so the grid stays rectangular.
                    if cells.count < header.count { cells += Array(repeating: "", count: header.count - cells.count) }
                    rows.append(Array(cells.prefix(header.count)))
                    i += 1
                }
                blocks.append(.table(header: header, rows: rows))
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph(at: i)
                var quoted: [String] = []
                while i < lines.count {
                    let q = lines[i].trimmingCharacters(in: .whitespaces)
                    guard q.hasPrefix(">") else { break }
                    quoted.append(String(q.dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                let joined = quoted.joined(separator: "\n")
                if parseImages && !joined.isEmpty {
                    let parts = ChatReplyImage.splitParagraph(
                        joined,
                        handleFences: parseFences,
                        inHTMLComment: &inHTMLComment,
                        hasLaterCommentClose: hasLaterCommentClose(from: i)
                    )
                    for part in parts {
                        switch part {
                        case .paragraph(let text):
                            blocks.append(.quote(text))
                        case .image(let path, let alt):
                            blocks.append(.image(path: path, alt: alt))
                        default:
                            blocks.append(part)
                        }
                    }
                } else {
                    blocks.append(.quote(joined))
                }
                continue
            }

            if let first = listItem(line) {
                flushParagraph(at: i)
                var nextByDepth: [Int: Int] = [:]
                var previousDepth = first.item.depth
                func resolveMarker(ordered: Bool, depth: Int, number: Int) -> String {
                    if depth < previousDepth {
                        for d in (depth + 1)...previousDepth {
                            nextByDepth.removeValue(forKey: d)
                        }
                    }
                    previousDepth = depth
                    guard ordered else {
                        nextByDepth.removeValue(forKey: depth)
                        return "•"
                    }
                    let current = nextByDepth[depth] ?? number
                    nextByDepth[depth] = current + 1
                    return "\(current)."
                }
                let firstMarker = resolveMarker(ordered: first.ordered, depth: first.item.depth, number: first.number)
                var items = [ChatMarkdownListItem(
                    text: first.item.text, depth: first.item.depth, checked: first.item.checked, marker: firstMarker
                )]
                var itemEndLines = [i + 1]
                var parentColumns: [(depth: Int, contentColumn: Int)] = [(first.item.depth, first.contentColumn)]
                i += 1
                while i < lines.count {
                    let next = lines[i]
                    if next.trimmingCharacters(in: .whitespaces).isEmpty {
                        // A blank line inside a list continues it when another top-level item of
                        // the same kind follows, or a child item indented to any enclosing parent's
                        // content column follows (unwinding narrower/deeper inner items, #916/#924/#934).
                        if i + 1 < lines.count, let after = listItem(lines[i + 1]) {
                            let afterLeading = leadingWidth(lines[i + 1])
                            let sameTopLevel = after.ordered == first.ordered && after.item.depth == first.item.depth
                            let nestedChild = parentColumns.contains { afterLeading >= $0.contentColumn }
                            if sameTopLevel || nestedChild {
                                i += 1
                                continue
                            }
                        }
                        break
                    }
                    if let item = listItem(next) {
                        let itemLeading = leadingWidth(next)
                        guard item.ordered == first.ordered || item.item.depth > 0 else { break }
                        while let lastParent = parentColumns.last,
                              lastParent.depth > first.item.depth,
                              lastParent.depth != item.item.depth,
                              itemLeading < lastParent.contentColumn {
                            let popped = parentColumns.removeLast()
                            nextByDepth.removeValue(forKey: popped.depth)
                        }
                        let marker = resolveMarker(ordered: item.ordered, depth: item.item.depth, number: item.number)
                        items.append(ChatMarkdownListItem(
                            text: item.item.text, depth: item.item.depth, checked: item.item.checked, marker: marker
                        ))
                        itemEndLines.append(i + 1)
                        while let lastParent = parentColumns.last, lastParent.depth >= item.item.depth {
                            parentColumns.removeLast()
                        }
                        parentColumns.append((item.item.depth, item.contentColumn))
                        i += 1
                        continue
                    }
                    let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                    let nextLeading = leadingWidth(next)
                    // A thematic break dedented out of every active list item ends the list instead
                    // of becoming lazy continuation text (#925, #934); unwinding inner items by
                    // content column preserves an outer list when an ancestor still contains it.
                    if isRule(nextTrimmed) {
                        while let lastParent = parentColumns.last, nextLeading < lastParent.contentColumn {
                            let popped = parentColumns.removeLast()
                            if popped.depth > first.item.depth {
                                nextByDepth.removeValue(forKey: popped.depth)
                            }
                        }
                        if parentColumns.isEmpty {
                            break
                        }
                    }
                    // A lazy continuation line belongs to the previous item.
                    if leadingWidth(next) > 0 || !startsBlock(nextTrimmed, parseFences: parseFences) {
                        let last = items.removeLast()
                        items.append(ChatMarkdownListItem(
                            text: last.text + "\n" + nextTrimmed,
                            depth: last.depth, checked: last.checked, marker: last.marker))
                        itemEndLines[itemEndLines.count - 1] = i + 1
                        i += 1
                        continue
                    }
                    break
                }
                if parseImages {
                    items = zip(items, itemEndLines).map { item, endLine in
                        let extracted = ChatReplyImage.extractInlineImages(
                            item.text,
                            inHTMLComment: &inHTMLComment,
                            hasLaterCommentClose: hasLaterCommentClose(from: endLine)
                        )
                        return ChatMarkdownListItem(
                            text: extracted.text,
                            depth: item.depth,
                            checked: item.checked,
                            marker: item.marker,
                            images: extracted.images
                        )
                    }
                }
                blocks.append(.list(ordered: first.ordered, start: first.number, items: items))
                continue
            }

            paragraph.append(trimmed)
            i += 1
        }
        flushParagraph(at: lines.count)
        return blocks
    }

    // MARK: - Pieces

    private static func startsBlock(_ trimmed: String, parseFences: Bool) -> Bool {
        (parseFences && (trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")))
            || trimmed.hasPrefix(">") || heading(trimmed) != nil || isRule(trimmed)
    }

    /// The diagram a fence's info string names (its first word, any case), if the app draws it.
    private static func diagramKind(_ language: String, source: String) -> String? {
        switch language.split(whereSeparator: \.isWhitespace).first.map({ $0.lowercased() }) {
        case "mermaid": return "mermaid"
        case "svg": return "svg"
        case "xml": return SVGDiagram.looksLikeSVG(source) ? "svg" : nil
        default: return nil
        }
    }

    private static func isRule(_ trimmed: String) -> Bool {
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func heading(_ trimmed: String) -> (Int, String)? {
        let hashes = trimmed.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.first == " " else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") { text.removeLast() }
        return (hashes, text.trimmingCharacters(in: .whitespaces))
    }

    /// The header cells when `trimmed` opens a GitHub table: a line with a pipe outside
    /// inline code, then a delimiter row of as many cells, each dashes with optional
    /// alignment colons, three characters at least (`---`, `:--:`, `--:`). Prose with a
    /// stray pipe stays prose.
    private static func tableHeader(_ trimmed: String, separator: String?) -> [String]? {
        guard let separator, hasPipe(trimmed) else { return nil }
        let header = cells(trimmed)
        let delimiters = cells(separator.trimmingCharacters(in: .whitespaces))
        guard delimiters.count == header.count, delimiters.allSatisfy(isDelimiterCell) else { return nil }
        return header
    }

    /// `:?-+:?`, at least three characters.
    private static func isDelimiterCell(_ cell: String) -> Bool {
        var body = Substring(cell)
        if body.first == ":" { body.removeFirst() }
        if body.last == ":" { body.removeLast() }
        return cell.count >= 3 && !body.isEmpty && body.allSatisfy { $0 == "-" }
    }

    /// A pipe that separates cells: not escaped, not inside a code span.
    private static func hasPipe(_ row: String) -> Bool {
        splitCells(row).count > 1
    }

    private static func cells(_ row: String) -> [String] {
        var parts = splitCells(row)
        if parts.count > 1, parts.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { parts.removeFirst() }
        if parts.count > 1, parts.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { parts.removeLast() }
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Splits on cell-separating pipes; an escaped `\|` and pipes inside backtick code stay
    /// in the cell (the escape's backslash is dropped).
    private static func splitCells(_ row: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inCode = false
        var escaped = false
        for char in row {
            if escaped {
                if char != "|" { current.append("\\") }
                current.append(char)
                escaped = false
            } else if char == "\\" {
                escaped = true
            } else if char == "`" {
                inCode.toggle()
                current.append(char)
            } else if char == "|", !inCode {
                parts.append(current)
                current = ""
            } else {
                current.append(char)
            }
        }
        if escaped { current.append("\\") }
        parts.append(current)
        return parts
    }

    private static func leadingWidth(_ line: String) -> Int {
        var width = 0
        for char in line {
            if char == " " { width += 1 } else if char == "\t" { width += 2 } else { break }
        }
        return width
    }

    private static func listItem(_ line: String) -> (ordered: Bool, number: Int, contentColumn: Int, item: ChatMarkdownListItem)? {
        let leading = leadingWidth(line)
        let depth = leading / 2
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        // Thematic breaks (`- - -`, `* * *`, `_ _ _`) take precedence over list items (#916).
        guard !isRule(trimmed) else { return nil }
        var ordered = false
        var number = 1
        let markerLen: Int
        var rest: Substring
        if let marker = trimmed.first, "-*+".contains(marker), trimmed.dropFirst().first == " " {
            markerLen = 1
            rest = trimmed.dropFirst(2)
        } else {
            let digits = trimmed.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty, digits.count <= 9 else { return nil }
            let after = trimmed.dropFirst(digits.count)
            guard let dot = after.first, dot == "." || dot == ")", after.dropFirst().first == " " else { return nil }
            ordered = true
            number = Int(digits) ?? 1
            markerLen = digits.count + 1
            rest = after.dropFirst(2)
        }
        let extraPadding = rest.prefix { $0 == " " || $0 == "\t" }
        let rawExtraWidth = rest.dropFirst(extraPadding.count).isEmpty
            ? 0
            : extraPadding.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
        // CommonMark §5.2: 5+ spaces after the marker start an indented code block inside
        // the item, so only 1 space counts as marker padding (#933).
        let extraWidth = (1 + rawExtraWidth) > 4 ? 0 : rawExtraWidth
        let contentColumn = leading + markerLen + 1 + extraWidth
        rest = rest.dropFirst(extraPadding.count)
        // `[ ]` / `[x]` followed by a space or nothing: an empty task item is still one.
        var checked: Bool?
        for (box, value) in [("[ ]", false), ("[x]", true), ("[X]", true)] where rest.hasPrefix(box) {
            let after = rest.dropFirst(box.count)
            guard after.isEmpty || after.first == " " else { continue }
            checked = value
            rest = after
            break
        }
        return (ordered, number, contentColumn, ChatMarkdownListItem(
            text: rest.trimmingCharacters(in: .whitespaces), depth: depth, checked: checked))
    }
}
