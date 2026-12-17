import Foundation

/// Pure filtering, search, and bounded preview classification for Gram file attachments
/// exchanged with a single agent on a specific machine.
///
/// Lives in HerdrKit so host/agent isolation, search, and snippet extraction are
/// unit-tested on Linux rather than verified only by reading the SwiftUI view.
public enum GramAgentFiles {
    /// How a file row previews its content before the owner opens it.
    public enum PreviewKind: Equatable, Sendable {
        /// Raster image within `GramImagePreview.maxPrefetchBytes`: eligible for bounded
        /// lazy thumbnail prefetch.
        case image
        /// Small text/source file within `maxTextSnippetBytes`: eligible for bounded lazy
        /// text snippet prefetch.
        case text
        /// Everything else (binary, archives, PDFs, SVG, oversized images/text): never
        /// downloaded unasked; falls back to type, size, and date metadata.
        case metadata
    }

    /// Largest text file proactively fetched for a two-line row snippet.
    public static let maxTextSnippetBytes: UInt64 = 256 * 1024
    /// Prefix bytes inspected when extracting a text snippet.
    public static let maxSnippetInspectBytes = 4096

    private static let textMIMEs: Set<String> = [
        "application/json",
        "application/xml",
        "application/javascript",
        "application/x-javascript",
        "application/typescript",
        "application/yaml",
        "application/x-yaml",
        "application/toml",
        "application/sql",
        "application/x-sh",
        "application/x-shellscript",
    ]

    private static let textExtensions: Set<String> = [
        "md", "markdown", "mdx", "txt", "text", "log", "csv", "tsv",
        "json", "jsonl", "yaml", "yml", "toml", "ini", "cfg", "conf", "env",
        "xml", "html", "htm", "css", "scss", "sql", "graphql",
        "swift", "rs", "go", "py", "rb", "js", "jsx", "ts", "tsx", "mjs", "cjs",
        "c", "h", "cc", "cpp", "hpp", "m", "mm", "java", "kt", "kts", "zig",
        "sh", "bash", "zsh", "fish", "diff", "patch", "dockerfile", "makefile",
    ]

    /// Whether `message` carries a live (non-expired) file attachment sent to or from
    /// `agent` on `agent`'s machine.
    ///
    /// Strictly isolates both agent identity and machine/host:
    /// - Local agents (`machineID == nil`) never match federated routing names (`<alias>/…`)
    ///   or messages stamped with a remote `machineLabel`.
    /// - Federated agents (`machineID != nil`) match only routing names carrying that exact
    ///   `<machineID>/` prefix (case-insensitive) and the agent's local name or pane ID.
    /// - Unclaimed open-queue owner posts (`to == nil && grabbedBy == nil`) never match.
    /// - Expired or fileless messages never match.
    public static func belongs(_ message: GramMessage, to agent: AgentInfo?) -> Bool {
        guard message.file != nil, let agent else { return false }
        guard let routing = routingTarget(of: message) else { return false }
        guard let parsed = splitRouting(routing) else { return false }

        if let machineID = nonEmpty(agent.machineID) {
            guard let targetHost = parsed.host,
                  targetHost.caseInsensitiveCompare(machineID) == .orderedSame
            else { return false }

            let localName = stripPrefix(machineID, from: nonEmpty(agent.name))
            let localPane = stripPrefix(machineID, from: nonEmpty(agent.paneID))
            return matchesLocalIdentity(parsed.local, name: localName, pane: localPane)
        } else {
            // Local agent on the connected host: refuse federated prefixes and remote labels.
            guard parsed.host == nil else { return false }
            if let label = message.machineLabel, !label.isEmpty { return false }
            let localName = nonEmpty(agent.name)
            let localPane = nonEmpty(agent.paneID)
            return matchesLocalIdentity(parsed.local, name: localName, pane: localPane)
        }
    }

    /// Filters `messages` to live attachments belonging to `agent` that match `query`,
    /// preserving order and deduplicating by message ID.
    public static func filter(
        _ messages: [GramMessage],
        for agent: AgentInfo?,
        query: String = ""
    ) -> [GramMessage] {
        guard agent != nil else { return [] }
        var seen = Set<String>()
        var result: [GramMessage] = []
        for message in messages {
            guard belongs(message, to: agent),
                  matches(message, query: query),
                  seen.insert(message.id).inserted
            else { continue }
            result.append(message)
        }
        return result
    }

    /// Whether `message`'s attachment metadata or caption matches `query`.
    public static func matches(_ message: GramMessage, query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        guard let file = message.file else { return false }
        if file.name.localizedCaseInsensitiveContains(needle) { return true }
        if file.mime.localizedCaseInsensitiveContains(needle) { return true }
        if !message.text.isEmpty, message.text.localizedCaseInsensitiveContains(needle) { return true }
        return false
    }

    /// Classifies how a row should preview `file` without downloading oversized or binary files.
    public static func previewKind(for file: GramFile) -> PreviewKind {
        let mime = normalizedMIME(file.mime)
        if file.isImage {
            // SVG is vector XML that ImageIO does not rasterize as a thumbnail bitmap.
            if mime == "image/svg+xml" { return .metadata }
            return GramImagePreview.shouldPrefetch(file) ? .image : .metadata
        }
        if isTextFile(file, normalizedMIME: mime) {
            return file.size > 0 && file.size <= maxTextSnippetBytes ? .text : .metadata
        }
        return .metadata
    }

    /// Extracts a compact multi-line UTF-8 snippet from `data`, or `nil` for binary or
    /// empty content. Reads at most `maxSnippetInspectBytes` and trims incomplete trailing
    /// UTF-8 sequences safely.
    public static func textSnippet(
        from data: Data,
        maxLines: Int = 2,
        maxChars: Int = 180
    ) -> String? {
        guard !data.isEmpty, maxLines > 0, maxChars > 0 else { return nil }
        let sample = data.prefix(maxSnippetInspectBytes)
        // Reject NUL bytes (binary payload masquerading as text).
        if sample.contains(0) { return nil }

        guard let decoded = decodeUTF8Prefix(sample) else { return nil }
        var lines: [String] = []
        lines.reserveCapacity(maxLines)
        for rawLine in decoded.split(whereSeparator: \.isNewline) {
            let collapsed = rawLine
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            guard !collapsed.isEmpty else { continue }
            lines.append(collapsed)
            if lines.count >= maxLines { break }
        }
        guard !lines.isEmpty else { return nil }
        let joined = lines.joined(separator: "\n")
        if joined.count <= maxChars { return joined }
        let clipped = joined.prefix(max(1, maxChars - 1))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return clipped.isEmpty ? nil : "\(clipped)…"
    }

    /// Short uppercase type label for metadata fallback (e.g. `"MD"`, `"PNG"`, `"PDF"`, `"FILE"`).
    public static func fileTypeLabel(for file: GramFile) -> String {
        let ext = fileExtension(of: file.name)
        if !ext.isEmpty, ext.count <= 6, ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
            return ext.uppercased()
        }
        let mime = normalizedMIME(file.mime)
        if let slash = mime.firstIndex(of: "/") {
            var subtype = String(mime[mime.index(after: slash)...])
            if let plus = subtype.firstIndex(of: "+") {
                subtype = String(subtype[..<plus])
            }
            if subtype.hasPrefix("x-") {
                subtype = String(subtype.dropFirst(2))
            }
            switch subtype {
            case "plain": return "TEXT"
            case "octet-stream", "": return "FILE"
            case "markdown": return "MD"
            case "jpeg": return "JPG"
            default:
                if subtype.count <= 8, subtype.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                    return subtype.uppercased()
                }
            }
        }
        return "FILE"
    }

    // MARK: - Internals

    private static func routingTarget(of message: GramMessage) -> String? {
        switch message.direction {
        case .agentToOwner:
            return nonEmpty(message.from)
        case .ownerToAgent:
            if let to = nonEmpty(message.to) { return to }
            if let grabbedBy = nonEmpty(message.grabbedBy) { return grabbedBy }
            return nil
        }
    }

    private static func splitRouting(_ raw: String) -> (host: String?, local: String)? {
        guard !raw.isEmpty else { return nil }
        guard let slash = raw.firstIndex(of: "/") else {
            return (nil, raw)
        }
        // Leading or trailing slash is malformed; never match.
        let after = raw.index(after: slash)
        guard slash != raw.startIndex, after < raw.endIndex else { return nil }
        return (String(raw[..<slash]), String(raw[after...]))
    }

    private static func stripPrefix(_ host: String, from raw: String?) -> String? {
        guard let raw else { return nil }
        let prefix = "\(host)/"
        if raw.count > prefix.count,
           raw.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame {
            return String(raw.dropFirst(prefix.count))
        }
        return raw
    }

    private static func matchesLocalIdentity(_ targetLocal: String, name: String?, pane: String?) -> Bool {
        if let name, targetLocal.caseInsensitiveCompare(name) == .orderedSame { return true }
        if let pane, targetLocal.caseInsensitiveCompare(pane) == .orderedSame { return true }
        if let pane, let name {
            let combined = "\(pane)/\(name)"
            if targetLocal.caseInsensitiveCompare(combined) == .orderedSame { return true }
        }
        return false
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static func normalizedMIME(_ raw: String) -> String {
        let base = raw.split(separator: ";", maxSplits: 1).first.map(String.init) ?? raw
        return base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func fileExtension(of name: String) -> String {
        let base = name.split(separator: "/").last.map(String.init) ?? name
        guard let dot = base.lastIndex(of: "."), dot != base.startIndex else { return "" }
        let after = base.index(after: dot)
        guard after < base.endIndex else { return "" }
        return String(base[after...]).lowercased()
    }

    private static func isTextFile(_ file: GramFile, normalizedMIME mime: String) -> Bool {
        if mime.hasPrefix("text/") { return true }
        if textMIMEs.contains(mime) { return true }
        if mime.hasSuffix("+json") || mime.hasSuffix("+xml") { return true }
        if mime.isEmpty || mime == "application/octet-stream" {
            return textExtensions.contains(fileExtension(of: file.name))
        }
        return false
    }

    private static func decodeUTF8Prefix(_ sample: Data) -> String? {
        // Trim at most 3 trailing bytes in case the prefix cut a multi-byte UTF-8 scalar.
        var end = sample.endIndex
        for _ in 0..<4 {
            if let text = String(data: sample[sample.startIndex..<end], encoding: .utf8) {
                return text
            }
            guard end > sample.startIndex else { return nil }
            end = sample.index(before: end)
        }
        return nil
    }
}
