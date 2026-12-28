import Foundation

/// The nine chart types supported by `:::chart` blocks (SPEC-charts.md).
public enum ChatChartType: String, Equatable, Hashable, Sendable, CaseIterable {
    case line
    case bars
    case stacked
    case ranking
    case parts
    case change
    case timeline
    case heatmap
    case scatter

    /// Resolves a canonical type name or alias (case-insensitive). Returns nil for unknown types.
    public static func parse(_ raw: String) -> ChatChartType? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "line", "area": return .line
        case "bars", "bar", "column": return .bars
        case "stacked": return .stacked
        case "ranking", "hbar": return .ranking
        case "parts", "pie", "donut": return .parts
        case "change", "beforeafter", "dumbbell": return .change
        case "timeline", "gantt", "plan": return .timeline
        case "heatmap": return .heatmap
        case "scatter": return .scatter
        default: return nil
        }
    }
}

/// A parsed cell value inside a chart series.
public enum ChatChartCellValue: Equatable, Hashable, Sendable {
    case number(Double)
    /// Normalized ISO-8601 calendar date (`YYYY-MM-DD`) for `timeline` charts.
    case date(String)
    /// Missing value: empty cell, `-`, `−`, or `n/a`.
    case gap

    public var numberValue: Double? {
        if case .number(let v) = self { return v }
        return nil
    }

    public var dateValue: String? {
        if case .date(let d) = self { return d }
        return nil
    }

    public var isGap: Bool {
        if case .gap = self { return true }
        return false
    }
}

/// One column of values in a `ChatChartModel`.
public struct ChatChartSeries: Equatable, Hashable, Sendable {
    public let name: String
    public let values: [ChatChartCellValue]
    /// Original cell text from the Markdown table, preserved for formatted display.
    public let rawValues: [String]

    public init(name: String, values: [ChatChartCellValue], rawValues: [String] = []) {
        self.name = name
        self.values = values
        self.rawValues = rawValues.isEmpty ? values.map { Self.defaultRaw($0) } : rawValues
    }

    private static func defaultRaw(_ value: ChatChartCellValue) -> String {
        switch value {
        case .number(let v): return ChatChartFormatter.number(v)
        case .date(let d): return d
        case .gap: return "—"
        }
    }
}

/// A validated, pure-value chart parsed from a closed `:::chart` block.
public struct ChatChartModel: Equatable, Hashable, Sendable {
    public let type: ChatChartType
    public let title: String?
    public let unit: String?
    public let highlight: String?
    public let note: String?
    public let labels: [String]
    public let series: [ChatChartSeries]
    /// Exact original table header and rows, kept for "Show as table" and "Copy".
    public let tableHeader: [String]
    public let tableRows: [[String]]

    public init(
        type: ChatChartType,
        title: String?,
        unit: String?,
        highlight: String?,
        note: String?,
        labels: [String],
        series: [ChatChartSeries],
        tableHeader: [String],
        tableRows: [[String]]
    ) {
        self.type = type
        self.title = title
        self.unit = unit
        self.highlight = highlight
        self.note = note
        self.labels = labels
        self.series = series
        self.tableHeader = tableHeader
        self.tableRows = tableRows
    }

    /// Highlighted row index, resolved from `highlight` (exact then case-insensitive) or the
    /// type's default rule: last point for `line`, maximum for `bars`/`ranking`/`parts`/`heatmap`.
    public var highlightedRowIndex: Int? {
        if let highlight {
            if let exact = labels.firstIndex(of: highlight) { return exact }
            let lower = highlight.lowercased()
            if let folded = labels.firstIndex(where: { $0.lowercased() == lower }) { return folded }
            // If highlight matches a series name instead, do not force a default row highlight.
            if highlightedSeriesIndex != nil { return nil }
        }
        switch type {
        case .line:
            guard let first = series.first else { return nil }
            return first.values.lastIndex(where: { !$0.isGap })
        case .bars, .ranking, .parts:
            guard let first = series.first else { return nil }
            var bestIndex: Int?
            var bestValue = -Double.infinity
            for (idx, val) in first.values.enumerated() {
                if let n = val.numberValue, n > bestValue {
                    bestValue = n
                    bestIndex = idx
                }
            }
            return bestIndex
        case .heatmap:
            var bestRow: Int?
            var bestValue = -Double.infinity
            for row in labels.indices {
                for s in series where row < s.values.count {
                    if let n = s.values[row].numberValue, n > bestValue {
                        bestValue = n
                        bestRow = row
                    }
                }
            }
            return bestRow
        case .stacked, .change, .timeline, .scatter:
            return nil
        }
    }

    /// Highlighted series index when `highlight` names a series header (exact then case-insensitive).
    public var highlightedSeriesIndex: Int? {
        guard let highlight else { return nil }
        if let exact = series.firstIndex(where: { $0.name == highlight }) { return exact }
        let lower = highlight.lowercased()
        return series.firstIndex(where: { $0.name.lowercased() == lower })
    }

    /// True when this is a numeric chart whose non-gap values are all zero.
    public var isAllZero: Bool {
        guard type != .timeline else { return false }
        var sawNumber = false
        for s in series {
            for v in s.values {
                if let n = v.numberValue {
                    sawNumber = true
                    if n != 0 { return false }
                }
            }
        }
        return sawNumber
    }

    /// Accessible title for VoiceOver.
    public var accessibilityTitle: String {
        if let title, !title.isEmpty { return title }
        return "\(type.rawValue.capitalized) chart"
    }

    /// One-sentence summary for VoiceOver and read-aloud.
    public var summary: String {
        let count = labels.count
        let unitSuffix = unit.map { " (\($0))" } ?? ""
        switch type {
        case .timeline:
            return "\(type.rawValue.capitalized) chart with \(count) items\(unitSuffix)."
        case .parts:
            if let idx = highlightedRowIndex, idx < labels.count,
               let first = series.first, idx < first.values.count,
               let val = first.values[idx].numberValue {
                let total = first.values.compactMap(\.numberValue).reduce(0, +)
                let rawPct = (total > 0 && total.isFinite && val.isFinite) ? (val / total * 100).rounded() : 0
                let pct = rawPct.isFinite ? Int(max(0, min(100, rawPct))) : 0
                return "Segmented chart with \(count) parts\(unitSuffix); largest is \(labels[idx]) at \(pct)%."
            }
            return "Segmented chart with \(count) parts\(unitSuffix)."
        case .change:
            return "Before-and-after chart comparing \(count) items\(unitSuffix)."
        case .heatmap:
            return "Heatmap with \(count) rows and \(series.count) columns\(unitSuffix)."
        case .scatter:
            return "Scatter chart with \(count) points\(unitSuffix)."
        case .line, .bars, .stacked, .ranking:
            if let idx = highlightedRowIndex, idx < labels.count,
               let first = series.first, idx < first.values.count,
               let val = first.values[idx].numberValue {
                let formatted = first.rawValues.indices.contains(idx) && !first.rawValues[idx].isEmpty
                    ? first.rawValues[idx]
                    : ChatChartFormatter.number(val)
                return "\(type.rawValue.capitalized) chart with \(count) items\(unitSuffix); \(labels[idx]) is \(formatted)."
            }
            return "\(type.rawValue.capitalized) chart with \(count) items\(unitSuffix)."
        }
    }

    /// Plain GFM table text for "Copy".
    public var markdownTable: String {
        var lines: [String] = []
        lines.append("| " + tableHeader.joined(separator: " | ") + " |")
        lines.append("| " + tableHeader.map { _ in "---" }.joined(separator: " | ") + " |")
        for row in tableRows {
            let padded = row.count < tableHeader.count
                ? row + Array(repeating: "", count: tableHeader.count - row.count)
                : Array(row.prefix(tableHeader.count))
            lines.append("| " + padded.joined(separator: " | ") + " |")
        }
        return lines.joined(separator: "\n")
    }
}

/// One fact item in a `:::stats` block (`value · label` or `before → after · label`).
public struct ChatStatItem: Equatable, Hashable, Sendable {
    public let value: String
    public let before: String?
    public let label: String

    public init(value: String, before: String? = nil, label: String) {
        self.value = value
        self.before = before
        self.label = label
    }
}

/// Status of one item in a `:::steps` block.
public enum ChatStepStatus: String, Equatable, Hashable, Sendable {
    case done
    case failed
    case pending
}

/// One checklist item in a `:::steps` block.
public struct ChatStepItem: Equatable, Hashable, Sendable {
    public let status: ChatStepStatus
    public let text: String
    public let depth: Int

    public init(status: ChatStepStatus, text: String, depth: Int = 0) {
        self.status = status
        self.text = text
        self.depth = depth
    }
}

/// One node in a `:::tree` block.
public struct ChatTreeItem: Equatable, Hashable, Sendable {
    public let name: String
    public let depth: Int
    public let isDirectory: Bool

    public init(name: String, depth: Int, isDirectory: Bool) {
        self.name = name
        self.depth = depth
        self.isDirectory = isDirectory
    }
}

/// Pure formatting helpers shared by chart model, layout, and views.
public enum ChatChartFormatter {
    public static let maxDecimals = 10

    /// Formats a finite numeric value without losing small decimals (up to 10 places) and
    /// without trapping on huge magnitudes (`1e20`, `1e300`, `NaN`, `Infinity`).
    public static func number(_ value: Double, decimals: Int? = nil) -> String {
        guard value.isFinite else { return "0" }
        if value == 0 { return "0" }
        let absVal = abs(value)
        if absVal >= 1e15 {
            return formatScientific(value)
        }
        let rounded = value.rounded()
        if decimals == nil, absVal < 1e15, rounded == value, let intVal = Int64(exactly: rounded) {
            return absVal >= 1000 ? formatGroupedInteger(intVal) : String(intVal)
        }
        let places = min(maxDecimals, max(0, decimals ?? decimalPlaces(of: absVal)))
        if places == 0, let intVal = Int64(exactly: rounded) {
            return absVal >= 1000 ? formatGroupedInteger(intVal) : String(intVal)
        }
        let formatted = String(format: "%.\(places)f", value)
        return decimals == nil ? trimTrailingZeros(formatted) : formatted
    }

    /// Compact axis tick label (`12k`, `1.5M`, `0.001`, `1e20`), deriving decimal precision
    /// from `step` when provided so small steps never round distinct ticks to `0`.
    public static func axisTick(_ value: Double, step: Double? = nil) -> String {
        guard value.isFinite else { return "0" }
        if value == 0 { return "0" }
        let absVal = abs(value)
        if absVal >= 1e15 {
            return formatScientific(value)
        }
        if absVal >= 1_000_000_000 {
            return trimTrailingZeros(String(format: "%.1f", value / 1_000_000_000)) + "B"
        }
        if absVal >= 1_000_000 {
            return trimTrailingZeros(String(format: "%.1f", value / 1_000_000)) + "M"
        }
        if absVal >= 10_000 {
            return trimTrailingZeros(String(format: "%.1f", value / 1_000)) + "k"
        }
        let stepPlaces = step.map(tickDecimals(forStep:)) ?? 0
        let valPlaces = decimalPlaces(of: absVal)
        let places = min(maxDecimals, max(stepPlaces, valPlaces))
        if places == 0 {
            return number(value)
        }
        return trimTrailingZeros(String(format: "%.\(places)f", value))
    }

    public static func tickDecimals(forStep step: Double) -> Int {
        guard step.isFinite, step > 0, step < 1 else { return 0 }
        return decimalPlaces(of: step)
    }

    public static func decimalPlaces(of absVal: Double) -> Int {
        guard absVal.isFinite, absVal > 0, absVal.rounded() != absVal else { return 0 }
        let s = String(format: "%.10g", absVal)
        if let eIdx = s.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            let mantissa = s[..<eIdx]
            let expStr = s[s.index(after: eIdx)...]
            guard let exp = Int(expStr), exp < 0 else { return 0 }
            let fracLen: Int
            if let dot = mantissa.firstIndex(of: ".") {
                fracLen = mantissa.distance(from: mantissa.index(after: dot), to: mantissa.endIndex)
            } else {
                fracLen = 0
            }
            return min(maxDecimals, -exp + fracLen)
        }
        guard let dot = s.firstIndex(of: ".") else { return 0 }
        return min(maxDecimals, s.distance(from: s.index(after: dot), to: s.endIndex))
    }

    private static func formatScientific(_ value: Double) -> String {
        let s = String(format: "%.3g", value)
        return s.replacingOccurrences(of: "e+0", with: "e")
            .replacingOccurrences(of: "e+", with: "e")
            .replacingOccurrences(of: "-", with: "−")
    }

    private static func formatGroupedInteger(_ value: Int64) -> String {
        let neg = value < 0
        let mag = value == Int64.min ? UInt64(Int64.max) + 1 : UInt64(abs(value))
        let digits = String(mag)
        var out = ""
        for (i, ch) in digits.reversed().enumerated() {
            if i > 0 && i % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return (neg ? "−" : "") + String(out.reversed())
    }

    private static func trimTrailingZeros(_ s: String) -> String {
        guard s.contains(".") else { return s }
        var out = s
        while out.last == "0" { out.removeLast() }
        if out.last == "." { out.removeLast() }
        return out == "-0" || out == "−0" ? "0" : out
    }
}

/// Pure parser for `:::chart`, `:::stats`, `:::steps`, and `:::tree` directives.
public enum ChatChartParser {
    public static let maxRows = 400
    public static let maxSeries = 8
    public static let knownOptionKeys: Set<String> = ["type", "unit", "highlight", "note"]

    public struct ChartOptions: Equatable, Sendable {
        public var type: String?
        public var unit: String?
        public var highlight: String?
        public var note: String?
    }

    public struct ParsedChartBlock: Equatable, Sendable {
        public let leading: [ChatMarkdownBlock]
        public let chart: ChatChartModel
        public let trailing: [ChatMarkdownBlock]
    }

    /// Attempts to parse a closed `:::chart` directive's body blocks into a chart plus any
    /// surrounding Markdown blocks. Returns nil when the body does not satisfy SPEC-charts.md,
    /// in which case the caller falls back to a plain `.section(title:blocks:)`.
    public static func parseChart(title: String?, body: [ChatMarkdownBlock]) -> ParsedChartBlock? {
        // Must contain exactly one GFM table at the top level of the directive body.
        var tableIndex: Int?
        for (idx, block) in body.enumerated() {
            if case .table = block {
                if tableIndex != nil { return nil }
                tableIndex = idx
            }
        }
        guard let tIdx = tableIndex, case .table(let header, let rows) = body[tIdx] else {
            return nil
        }

        // Check whether the paragraph directly before the table ends with (or is) an options line.
        var leading = Array(body[..<tIdx])
        let trailing = Array(body[(tIdx + 1)...])
        var options = ChartOptions()

        if let lastLeading = leading.last, case .paragraph(let text) = lastLeading {
            let lines = text.components(separatedBy: "\n")
            if let lastLine = lines.last, let parsed = parseOptionsLine(lastLine) {
                options = parsed
                let remainingLines = lines.dropLast()
                if remainingLines.isEmpty {
                    leading.removeLast()
                } else {
                    leading[leading.count - 1] = .paragraph(remainingLines.joined(separator: "\n"))
                }
            }
        }

        guard let model = buildModel(
            title: title,
            options: options,
            header: header,
            rows: rows
        ) else {
            return nil
        }

        return ParsedChartBlock(leading: leading, chart: model, trailing: trailing)
    }

    /// Parses a single options line (`key: value; key2: value2`). Returns nil unless the first
    /// `key: value` pair has a known key (`type`, `unit`, `highlight`, `note`, case-insensitive).
    public static func parseOptionsLine(_ line: String) -> ChartOptions? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ";", omittingEmptySubsequences: false)
        guard let firstPart = parts.first else { return nil }
        guard let firstPair = splitOptionPair(firstPart),
              knownOptionKeys.contains(firstPair.key) else {
            return nil
        }

        var options = ChartOptions()
        for part in parts {
            let piece = part.trimmingCharacters(in: .whitespaces)
            if piece.isEmpty { continue }
            guard let pair = splitOptionPair(Substring(piece)) else { continue }
            let value = pair.value.isEmpty ? nil : pair.value
            switch pair.key {
            case "type": options.type = value
            case "unit": options.unit = value
            case "highlight": options.highlight = value
            case "note": options.note = value
            default: break
            }
        }
        return options
    }

    private static func splitOptionPair(_ slice: Substring) -> (key: String, value: String)? {
        guard let colon = slice.firstIndex(of: ":") else { return nil }
        let key = slice[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        guard !key.isEmpty else { return nil }
        let value = slice[slice.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return (key, value)
    }

    private static func buildModel(
        title: String?,
        options: ChartOptions,
        header: [String],
        rows: [[String]]
    ) -> ChatChartModel? {
        guard header.count >= 2, !rows.isEmpty else { return nil }
        let seriesCount = header.count - 1
        guard rows.count <= maxRows, seriesCount <= maxSeries else { return nil }

        let labels = rows.map { $0.first ?? "" }

        let chartType: ChatChartType
        if let rawType = options.type {
            guard let parsed = ChatChartType.parse(rawType) else { return nil }
            chartType = parsed
        } else {
            chartType = inferType(labels: labels, seriesCount: seriesCount)
        }

        // Validate series count per chart type.
        switch chartType {
        case .line, .bars:
            guard seriesCount >= 1 else { return nil }
        case .stacked, .heatmap:
            guard seriesCount >= 2 else { return nil }
        case .ranking, .parts:
            guard seriesCount == 1 else { return nil }
        case .change, .scatter:
            guard seriesCount == 2 else { return nil }
        case .timeline:
            guard seriesCount == 1 || seriesCount == 2 else { return nil }
        }

        if chartType == .timeline {
            return buildTimelineModel(
                title: title, options: options, header: header, rows: rows, labels: labels
            )
        }

        // Parse numeric series.
        var seriesList: [ChatChartSeries] = []
        var anyNonGap = false
        for col in 1..<header.count {
            var values: [ChatChartCellValue] = []
            var raws: [String] = []
            values.reserveCapacity(rows.count)
            raws.reserveCapacity(rows.count)
            for row in rows {
                let raw = col < row.count ? row[col] : ""
                raws.append(raw)
                guard let parsed = parseNumericCell(raw) else { return nil }
                if case .number(let n) = parsed {
                    anyNonGap = true
                    if (chartType == .parts || chartType == .heatmap || chartType == .stacked) && n < 0 {
                        return nil
                    }
                }
                values.append(parsed)
            }
            seriesList.append(ChatChartSeries(name: header[col], values: values, rawValues: raws))
        }

        guard anyNonGap else { return nil }

        if chartType == .parts {
            let total = seriesList[0].values.compactMap(\.numberValue).reduce(0, +)
            guard total > 0 else { return nil }
        }

        if chartType == .scatter {
            let hasPair = (0..<rows.count).contains { i in
                seriesList[0].values[i].numberValue != nil && seriesList[1].values[i].numberValue != nil
            }
            guard hasPair else { return nil }
        }

        return ChatChartModel(
            type: chartType,
            title: title,
            unit: options.unit,
            highlight: options.highlight,
            note: options.note,
            labels: labels,
            series: seriesList,
            tableHeader: header,
            tableRows: rows
        )
    }

    private static func buildTimelineModel(
        title: String?,
        options: ChartOptions,
        header: [String],
        rows: [[String]],
        labels: [String]
    ) -> ChatChartModel? {
        let seriesCount = header.count - 1
        var seriesList: [ChatChartSeries] = []

        for col in 1..<header.count {
            var values: [ChatChartCellValue] = []
            var raws: [String] = []
            for row in rows {
                let raw = col < row.count ? row[col] : ""
                raws.append(raw)
                if isGapCell(raw) {
                    values.append(.gap)
                } else if let iso = parseDate(raw) {
                    values.append(.date(iso))
                } else {
                    return nil
                }
            }
            seriesList.append(ChatChartSeries(name: header[col], values: values, rawValues: raws))
        }

        // Every timeline row needs a start date; if an end date is present, end >= start.
        for row in 0..<rows.count {
            guard let startISO = seriesList[0].values[row].dateValue,
                  let startDays = daysSinceEpoch(isoDate: startISO) else {
                return nil
            }
            if seriesCount == 2, let endISO = seriesList[1].values[row].dateValue {
                guard let endDays = daysSinceEpoch(isoDate: endISO), endDays >= startDays else {
                    return nil
                }
            }
        }

        return ChatChartModel(
            type: .timeline,
            title: title,
            unit: options.unit,
            highlight: options.highlight,
            note: options.note,
            labels: labels,
            series: seriesList,
            tableHeader: header,
            tableRows: rows
        )
    }

    /// Infers chart type when `type:` is omitted (SPEC-charts.md):
    /// dates or months in the first column with at least 5 rows = line;
    /// one series with more than 7 rows or labels longer than 12 characters = ranking;
    /// else bars.
    public static func inferType(labels: [String], seriesCount: Int) -> ChatChartType {
        if labels.count >= 5 && labels.allSatisfy(looksLikeDateOrMonth) {
            return .line
        }
        if seriesCount == 1 && (labels.count > 7 || labels.contains(where: { $0.count > 12 })) {
            return .ranking
        }
        return .bars
    }

    // MARK: - Number parsing

    public static func isGapCell(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t == "-" || t == "−" { return true }
        return t.lowercased() == "n/a"
    }

    /// Parses one numeric cell into `.gap`, `.number(Double)`, or nil if non-numeric.
    /// SPEC-charts.md: optional currency sign, percent sign, spaces and thousands separators,
    /// minus as `-` or `−`. `12,480` = 12480, `12,5` = 12.5, `1.234,5` = 1234.5,
    /// `1,234.5` = 1234.5; a lone separator followed by exactly three digits is a thousands
    /// separator only for a comma.
    public static func parseNumericCell(_ raw: String) -> ChatChartCellValue? {
        if isGapCell(raw) { return .gap }
        guard let value = parseNumber(raw) else { return nil }
        return .number(value)
    }

    public static func parseNumber(_ raw: String) -> Double? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        // Normalize Unicode minus (U+2212) to ASCII hyphen.
        s = s.replacingOccurrences(of: "−", with: "-")

        // Extract optional leading sign.
        var negative = false
        func consumeSign() {
            s = s.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("-") {
                negative.toggle()
                s.removeFirst()
                s = s.trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("+") {
                s.removeFirst()
                s = s.trimmingCharacters(in: .whitespaces)
            }
        }

        consumeSign()

        // Strip optional leading currency symbol/code.
        let currencySymbols = ["€", "$", "£", "¥", "₹", "₩", "₽", "CHF", "EUR", "USD", "GBP"]
        for sym in currencySymbols {
            if s.hasPrefix(sym) {
                s.removeFirst(sym.count)
                s = s.trimmingCharacters(in: .whitespaces)
                break
            }
        }

        // Also handle sign after currency symbol (e.g. `€-12.5` or `$-5`).
        consumeSign()

        // Strip optional trailing percent or currency symbol.
        if s.hasSuffix("%") {
            s.removeLast()
            s = s.trimmingCharacters(in: .whitespaces)
        } else {
            for sym in currencySymbols {
                if s.hasSuffix(sym) {
                    s.removeLast(sym.count)
                    s = s.trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }

        // Strip spaces used as thousands separators (space, NBSP, narrow NBSP, thin space).
        let spaceChars: Set<Character> = [" ", "\u{00A0}", "\u{202F}", "\u{2009}"]
        s.removeAll { spaceChars.contains($0) }

        guard !s.isEmpty else { return nil }
        // Only ASCII digits, `.`, `,` may remain.
        guard s.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == "." || $0 == "," }) else {
            return nil
        }
        guard s.contains(where: { $0.isASCII && $0.isNumber }) else { return nil }

        let dotCount = s.filter { $0 == "." }.count
        let commaCount = s.filter { $0 == "," }.count

        let normalized: String
        if dotCount > 0 && commaCount > 0 {
            // Both present: whichever comes last is the decimal separator.
            guard let lastDot = s.lastIndex(of: "."), let lastComma = s.lastIndex(of: ",") else {
                return nil
            }
            if lastComma > lastDot {
                // `.` is thousands, `,` is decimal (e.g. `1.234,5`).
                guard commaCount == 1 else { return nil }
                let intPart = s[..<lastComma]
                let fracPart = s[s.index(after: lastComma)...]
                guard isValidThousandsGrouped(intPart, separator: ".") else { return nil }
                normalized = intPart.replacingOccurrences(of: ".", with: "") + "." + fracPart
            } else {
                // `,` is thousands, `.` is decimal (e.g. `1,234.5`).
                guard dotCount == 1 else { return nil }
                let intPart = s[..<lastDot]
                let fracPart = s[s.index(after: lastDot)...]
                guard isValidThousandsGrouped(intPart, separator: ",") else { return nil }
                normalized = intPart.replacingOccurrences(of: ",", with: "") + "." + fracPart
            }
        } else if commaCount > 0 {
            if commaCount > 1 {
                guard isValidThousandsGrouped(s[...], separator: ",") else { return nil }
                normalized = s.replacingOccurrences(of: ",", with: "")
            } else {
                // Lone comma: thousands separator iff followed by exactly 3 digits and preceded by 1..3 digits.
                let parts = s.split(separator: ",", omittingEmptySubsequences: false)
                guard parts.count == 2 else { return nil }
                if !parts[0].isEmpty && parts[0].count <= 3 && parts[1].count == 3 {
                    normalized = String(parts[0]) + String(parts[1])
                } else {
                    normalized = String(parts[0]) + "." + String(parts[1])
                }
            }
        } else if dotCount > 0 {
            if dotCount > 1 {
                guard isValidThousandsGrouped(s[...], separator: ".") else { return nil }
                normalized = s.replacingOccurrences(of: ".", with: "")
            } else {
                // Lone dot is ALWAYS a decimal separator (SPEC-charts.md).
                normalized = s
            }
        } else {
            normalized = s
        }

        guard let value = Double(normalized), value.isFinite else { return nil }
        return negative ? -value : value
    }

    private static func isValidThousandsGrouped(_ slice: Substring, separator: Character) -> Bool {
        let groups = slice.split(separator: separator, omittingEmptySubsequences: false)
        guard groups.count >= 2,
              let first = groups.first, !first.isEmpty, first.count <= 3 else {
            return false
        }
        return groups.dropFirst().allSatisfy { $0.count == 3 }
    }

    // MARK: - Date parsing

    private static let monthNumbers: [String: Int] = [
        "jan": 1, "january": 1,
        "feb": 2, "february": 2,
        "mar": 3, "march": 3,
        "apr": 4, "april": 4,
        "may": 5,
        "jun": 6, "june": 6,
        "jul": 7, "july": 7,
        "aug": 8, "august": 8,
        "sep": 9, "sept": 9, "september": 9,
        "oct": 10, "october": 10,
        "nov": 11, "november": 11,
        "dec": 12, "december": 12,
    ]

    /// Parses `YYYY-MM-DD`, `4 Jan 2027`, `Jan 4, 2027`, etc., into ISO `YYYY-MM-DD`.
    public static func parseDate(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        // ISO YYYY-MM-DD
        let isoParts = s.split(separator: "-", omittingEmptySubsequences: false)
        if isoParts.count == 3,
           isoParts[0].count == 4, isoParts[1].count == 2, isoParts[2].count == 2,
           let y = Int(isoParts[0]), let m = Int(isoParts[1]), let d = Int(isoParts[2]),
           isValidCalendarDate(year: y, month: m, day: d) {
            return formatISODate(year: y, month: m, day: d)
        }

        // Token-based `4 Jan 2027` or `Jan 4, 2027`
        let tokens = s
            .replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        if tokens.count == 3 {
            // `4 Jan 2027`
            if let d = Int(tokens[0]),
               let m = monthNumbers[tokens[1].lowercased()],
               tokens[2].count == 4, let y = Int(tokens[2]),
               isValidCalendarDate(year: y, month: m, day: d) {
                return formatISODate(year: y, month: m, day: d)
            }
            // `Jan 4 2027`
            if let m = monthNumbers[tokens[0].lowercased()],
               let d = Int(tokens[1]),
               tokens[2].count == 4, let y = Int(tokens[2]),
               isValidCalendarDate(year: y, month: m, day: d) {
                return formatISODate(year: y, month: m, day: d)
            }
        }
        return nil
    }

    /// True when `label` looks like a date or month (used for default chart-type inference).
    public static func looksLikeDateOrMonth(_ label: String) -> Bool {
        let s = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return false }
        if parseDate(s) != nil { return true }
        let lower = s.lowercased()
        if monthNumbers[lower] != nil { return true }

        // `YYYY-MM`
        let dashParts = s.split(separator: "-", omittingEmptySubsequences: false)
        if dashParts.count == 2,
           dashParts[0].count == 4, dashParts[1].count == 2,
           Int(dashParts[0]) != nil, let m = Int(dashParts[1]), (1...12).contains(m) {
            return true
        }

        // Two-token month/year or day/month: `Jan 2026`, `Jan '26`, `4 Jan`, `Jan 4`
        let tokens = lower.replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        if tokens.count == 2 {
            if monthNumbers[tokens[0]] != nil {
                let second = tokens[1].trimmingCharacters(in: CharacterSet(charactersIn: "'’"))
                if let n = Int(second), (1...31).contains(n) || (1900...2100).contains(n) || (0...99).contains(n) {
                    return true
                }
            }
            if monthNumbers[tokens[1]] != nil, let d = Int(tokens[0]), (1...31).contains(d) {
                return true
            }
        }
        return false
    }

    /// Pure Gregorian days since 1970-01-01 (Howard Hinnant's civil-to-days algorithm).
    public static func daysSinceEpoch(isoDate: String) -> Int? {
        let parts = isoDate.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              isValidCalendarDate(year: y, month: m, day: d) else {
            return nil
        }
        let yr = m <= 2 ? y - 1 : y
        let era = (yr >= 0 ? yr : yr - 399) / 400
        let yoe = yr - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146097 + doe - 719468
    }

    /// Converts days since 1970-01-01 back to `(year, month, day)`.
    public static func calendarDate(fromDaysSinceEpoch z: Int) -> (year: Int, month: Int, day: Int) {
        let z2 = z + 719468
        let era = (z2 >= 0 ? z2 : z2 - 146096) / 146097
        let doe = z2 - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp + (mp < 10 ? 3 : -9)
        return (y + (m <= 2 ? 1 : 0), m, d)
    }

    public static func shortMonthName(_ month: Int) -> String {
        let names = ["", "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        return (1...12).contains(month) ? names[month] : ""
    }

    private static func isValidCalendarDate(year: Int, month: Int, day: Int) -> Bool {
        guard (1...9999).contains(year), (1...12).contains(month), day >= 1 else { return false }
        let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDays = [0, 31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month]
        return day <= maxDays
    }

    private static func formatISODate(year: Int, month: Int, day: Int) -> String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    // MARK: - stats, steps, tree

    /// Parses a `:::stats` directive body. Every list item must be `value · label` or
    /// `before → after · label` (also accepts `->`). Returns nil to fall back to `.section`.
    public static func parseStats(body: [ChatMarkdownBlock]) -> [ChatStatItem]? {
        guard body.count == 1, case .list(_, _, let items) = body[0], !items.isEmpty else {
            return nil
        }
        var result: [ChatStatItem] = []
        result.reserveCapacity(items.count)
        for item in items {
            let parts = item.text.components(separatedBy: "·")
            guard parts.count >= 2 else { return nil }
            let lhs = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let label = parts.dropFirst().joined(separator: "·").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !lhs.isEmpty, !label.isEmpty else { return nil }
            if let range = lhs.range(of: "→") ?? lhs.range(of: "->") {
                let before = lhs[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                let after = lhs[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !before.isEmpty, !after.isEmpty else { return nil }
                result.append(ChatStatItem(value: after, before: before, label: label))
            } else {
                result.append(ChatStatItem(value: lhs, before: nil, label: label))
            }
        }
        return result
    }

    /// Parses a `:::steps` directive body. List items must start with `✓`, `✗`, or `○`
    /// (or task checkbox). Returns nil to fall back to `.section`.
    public static func parseSteps(body: [ChatMarkdownBlock]) -> [ChatStepItem]? {
        guard body.count == 1, case .list(_, _, let items) = body[0], !items.isEmpty else {
            return nil
        }
        var result: [ChatStepItem] = []
        result.reserveCapacity(items.count)
        for item in items {
            let trimmed = item.text.trimmingCharacters(in: .whitespaces)
            if let checked = item.checked {
                result.append(ChatStepItem(status: checked ? .done : .pending, text: trimmed, depth: item.depth))
                continue
            }
            guard let first = trimmed.first else { return nil }
            let status: ChatStepStatus
            switch first {
            case "✓", "✔": status = .done
            case "✗", "✘", "✕": status = .failed
            case "○", "◯": status = .pending
            default: return nil
            }
            let text = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
            result.append(ChatStepItem(status: status, text: text, depth: item.depth))
        }
        return result
    }

    /// Parses a `:::tree` directive body. Expects a nested list where directories end in `/`.
    public static func parseTree(body: [ChatMarkdownBlock]) -> [ChatTreeItem]? {
        guard body.count == 1, case .list(_, _, let items) = body[0], !items.isEmpty else {
            return nil
        }
        return items.map { item in
            let name = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return ChatTreeItem(name: name, depth: item.depth, isDirectory: name.hasSuffix("/"))
        }
    }
}
