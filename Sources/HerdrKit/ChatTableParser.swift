import Foundation

/// One parsed sheet in a spreadsheet or delimited table file (CSV / TSV).
public struct ChatTableSheet: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let headers: [String]
    public let rows: [[String]]
    public let columnCount: Int

    public init(id: String, name: String, headers: [String], rows: [[String]]) {
        self.id = id
        self.name = name
        self.headers = headers
        self.rows = rows
        let maxRowCols = rows.reduce(headers.count) { max($0, $1.count) }
        self.columnCount = maxRowCols
    }
}

/// Parsed tabular document ready for virtualized table rendering.
public struct ChatTableDocument: Equatable, Sendable {
    public let sheets: [ChatTableSheet]
    public let truncated: Bool
    public let truncationNote: String?

    public init(sheets: [ChatTableSheet], truncated: Bool = false, truncationNote: String? = nil) {
        self.sheets = sheets
        self.truncated = truncated
        self.truncationNote = truncationNote
    }
}

/// Pure-Swift, bounded RFC 4180 CSV/TSV parser with delimiter detection and strict limits.
public enum ChatTableParser {
    public static func parseDelimited(
        data: Data,
        filename: String,
        limits: ChatFileLimits = .default
    ) throws -> ChatTableDocument {
        guard data.count <= limits.maxSheetBytes else {
            throw ChatFileLoadError.tooLarge(limitBytes: limits.maxSheetBytes, actualBytes: UInt64(data.count))
        }
        if data.contains(0) {
            throw ChatFileLoadError.corrupted("This table file contains binary data and could not be opened.")
        }
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let ext = ChatFileKind.fileExtension(for: filename)
        let delimiter: Character = (ext == "tsv") ? "\t" : detectDelimiter(in: text)
        return parse(text: text, sheetName: ChatFile.displayTitle(fromFilename: filename), delimiter: delimiter, limits: limits)
    }

    public static func parse(
        text: String,
        sheetName: String = "Sheet 1",
        delimiter: Character = ",",
        limits: ChatFileLimits = .default
    ) -> ChatTableDocument {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ChatTableDocument(
                sheets: [ChatTableSheet(id: "sheet-0", name: sheetName, headers: [], rows: [])],
                truncated: false,
                truncationNote: nil
            )
        }

        var allRows: [[String]] = []
        var currentRow: [String] = []
        var field = ""
        var inQuotes = false
        var truncated = false
        var truncationReason: String?
        var totalCells = 0

        let chars = Array(text)
        var i = 0
        let n = chars.count

        func finishField() {
            if currentRow.count < limits.maxTableColumns {
                currentRow.append(field)
                totalCells += 1
            } else if !truncated {
                truncated = true
                truncationReason = "Showing the first \(limits.maxTableColumns) columns."
            }
            field.removeAll(keepingCapacity: true)
        }

        func finishRow() -> Bool {
            // Skip trailing empty line at EOF
            if currentRow.count == 1 && currentRow[0].isEmpty && i >= n {
                currentRow.removeAll(keepingCapacity: true)
                return true
            }
            allRows.append(currentRow)
            currentRow = []
            if allRows.count > limits.maxTableRows {
                truncated = true
                truncationReason = "Showing the first \(limits.maxTableRows) rows."
                return false
            }
            if totalCells >= limits.maxTableCells {
                truncated = true
                truncationReason = "Showing the first \(limits.maxTableCells) cells."
                return false
            }
            return true
        }

        while i < n {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < n && chars[i + 1] == "\"" {
                        field.append("\"")
                        i += 2
                    } else {
                        inQuotes = false
                        i += 1
                    }
                } else {
                    field.append(c)
                    i += 1
                }
            } else {
                if c == "\"" && field.isEmpty {
                    inQuotes = true
                    i += 1
                } else if c == delimiter {
                    finishField()
                    i += 1
                } else if c == "\r" {
                    finishField()
                    i += 1
                    if i < n && chars[i] == "\n" { i += 1 }
                    if !finishRow() { break }
                } else if c == "\n" {
                    finishField()
                    i += 1
                    if !finishRow() { break }
                } else {
                    field.append(c)
                    i += 1
                }
            }
        }

        if !truncated && (!field.isEmpty || !currentRow.isEmpty) {
            finishField()
            _ = finishRow()
        }

        guard let first = allRows.first else {
            return ChatTableDocument(
                sheets: [ChatTableSheet(id: "sheet-0", name: sheetName, headers: [], rows: [])],
                truncated: truncated,
                truncationNote: truncationReason
            )
        }
        let body = Array(allRows.dropFirst())
        let sheet = ChatTableSheet(id: "sheet-0", name: sheetName, headers: first, rows: body)
        return ChatTableDocument(sheets: [sheet], truncated: truncated, truncationNote: truncationReason)
    }

    /// Auto-detects comma, tab, or semicolon delimiter from the first few non-empty lines.
    static func detectDelimiter(in text: String) -> Character {
        let sampleLines = text.split(whereSeparator: \.isNewline).prefix(5)
        guard !sampleLines.isEmpty else { return "," }
        let candidates: [Character] = [",", "\t", ";"]
        var best: Character = ","
        var bestScore = -1
        for candidate in candidates {
            let counts = sampleLines.map { line -> Int in
                var inQuotes = false
                var count = 0
                for ch in line {
                    if ch == "\"" { inQuotes.toggle() }
                    else if !inQuotes && ch == candidate { count += 1 }
                }
                return count
            }
            let minCount = counts.min() ?? 0
            let total = counts.reduce(0, +)
            let score = minCount > 0 ? total * 10 + minCount : total
            if score > bestScore {
                bestScore = score
                best = candidate
            }
        }
        return bestScore > 0 ? best : ","
    }
}
