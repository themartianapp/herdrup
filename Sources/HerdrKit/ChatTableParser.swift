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
        let truncatedBySize = data.count > limits.maxSheetBytes
        let slice: Data
        if truncatedBySize {
            let prefix = data.prefix(max(1, limits.maxSheetBytes))
            if let lastNL = prefix.lastIndex(of: 0x0A) {
                slice = prefix.prefix(upTo: prefix.index(after: lastNL))
            } else if let lastCR = prefix.lastIndex(of: 0x0D) {
                slice = prefix.prefix(upTo: prefix.index(after: lastCR))
            } else {
                slice = prefix
            }
        } else {
            slice = data
        }
        if slice.contains(0) {
            throw ChatFileLoadError.corrupted("This table file contains binary data and could not be opened.")
        }
        var text = String(decoding: slice, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let ext = ChatFileKind.fileExtension(for: filename)
        let delimiter: Character = (ext == "tsv") ? "\t" : detectDelimiter(in: text)
        let doc = parse(text: text, sheetName: ChatFile.displayTitle(fromFilename: filename), delimiter: delimiter, limits: limits)
        if truncatedBySize {
            let rowCount = doc.sheets.first?.rows.count ?? 0
            let totalLabel = ChatPreviewFooter.formatBytes(data.count)
            let note = "Showing the first \(rowCount) rows of \(totalLabel). Save to view the full file."
            return ChatTableDocument(sheets: doc.sheets, truncated: true, truncationNote: note)
        }
        return doc
    }

    public static func parse(
        text: String,
        sheetName: String = "Sheet 1",
        delimiter: Character = ",",
        limits: ChatFileLimits = .default
    ) -> ChatTableDocument {
        let scalars = text.unicodeScalars
        guard scalars.contains(where: { !$0.properties.isWhitespace }) else {
            return ChatTableDocument(
                sheets: [ChatTableSheet(id: "sheet-0", name: sheetName, headers: [], rows: [])],
                truncated: false,
                truncationNote: nil
            )
        }

        let delimiterScalar = delimiter.unicodeScalars.first ?? UnicodeScalar(",")
        let quoteScalar = UnicodeScalar("\"")
        let crScalar = UnicodeScalar("\r")
        let lfScalar = UnicodeScalar("\n")
        let maxCellChars = max(1, limits.maxTableCellChars)

        var allRows: [[String]] = []
        var currentRow: [String] = []
        var field = ""
        var fieldScalarCount = 0
        var inQuotes = false
        var truncated = false
        var truncationReason: String?
        var totalCells = 0

        var idx = scalars.startIndex
        let end = scalars.endIndex

        func appendToField(_ scalar: UnicodeScalar) {
            if fieldScalarCount < maxCellChars {
                field.unicodeScalars.append(scalar)
                fieldScalarCount += 1
            } else if !truncated {
                truncated = true
                truncationReason = "Long cells were shortened to \(maxCellChars) characters."
            }
        }

        func finishField() {
            if currentRow.count < limits.maxTableColumns {
                currentRow.append(field)
                totalCells += 1
            } else if !truncated {
                truncated = true
                truncationReason = "Showing the first \(limits.maxTableColumns) columns."
            }
            field.removeAll(keepingCapacity: true)
            fieldScalarCount = 0
        }

        func finishRow() -> Bool {
            // Skip trailing empty line at EOF
            if currentRow.count == 1 && currentRow[0].isEmpty && idx >= end {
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

        var stoppedEarly = false
        while idx < end {
            let s = scalars[idx]
            if inQuotes {
                if s == quoteScalar {
                    let next = scalars.index(after: idx)
                    if next < end && scalars[next] == quoteScalar {
                        appendToField(quoteScalar)
                        idx = scalars.index(after: next)
                    } else {
                        inQuotes = false
                        idx = next
                    }
                } else {
                    appendToField(s)
                    idx = scalars.index(after: idx)
                }
            } else {
                if s == quoteScalar && fieldScalarCount == 0 {
                    inQuotes = true
                    idx = scalars.index(after: idx)
                } else if s == delimiterScalar {
                    finishField()
                    idx = scalars.index(after: idx)
                } else if s == crScalar || s == lfScalar {
                    finishField()
                    let next = scalars.index(after: idx)
                    if s == crScalar && next < end && scalars[next] == lfScalar {
                        idx = scalars.index(after: next)
                    } else {
                        idx = next
                    }
                    if !finishRow() {
                        stoppedEarly = true
                        break
                    }
                } else {
                    appendToField(s)
                    idx = scalars.index(after: idx)
                }
            }
        }

        if !stoppedEarly && (fieldScalarCount > 0 || !currentRow.isEmpty) {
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

    /// Auto-detects comma, tab, or semicolon delimiter from at most the first 8 KiB / 5 non-empty lines.
    static func detectDelimiter(in text: String) -> Character {
        let maxSampleScalars = 8_192
        var sampleLines: [String] = []
        var currentLine = ""
        var scanned = 0
        for s in text.unicodeScalars {
            if scanned >= maxSampleScalars { break }
            scanned += 1
            if s == "\r" || s == "\n" {
                if !currentLine.isEmpty {
                    sampleLines.append(currentLine)
                    currentLine.removeAll(keepingCapacity: true)
                    if sampleLines.count >= 5 { break }
                }
            } else {
                currentLine.unicodeScalars.append(s)
            }
        }
        if sampleLines.count < 5 && !currentLine.isEmpty {
            sampleLines.append(currentLine)
        }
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
