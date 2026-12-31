import Foundation

/// High-level file category shared between the side panel, reply cards, thumbnails, and viewers.
/// Matches the `kind` enum in `agent.files` and the cross-platform seam (`SPEC-step2.md`).
public enum ChatFileKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case image
    case pdf
    case sheet
    case document
    case slides
    case audio
    case video
    case page
    case text
    case archive
    case other

    /// Decodes unknown future kinds to `.other` so older clients stay compatible.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ChatFileKind(rawValue: raw.lowercased()) ?? .other
    }

    /// Short human-readable label used on reply cards and start-page tiles
    /// (e.g. "PDF, 2 pages", "Table, yesterday", "Video, 0:42, Thursday").
    public var displayLabel: String {
        switch self {
        case .image: return "Image"
        case .pdf: return "PDF"
        case .sheet: return "Table"
        case .document: return "Document"
        case .slides: return "Slides"
        case .audio: return "Audio"
        case .video: return "Video"
        case .page: return "Web page"
        case .text: return "Text"
        case .archive: return "Archive"
        case .other: return "File"
        }
    }

    /// SF Symbol name for compact indicators and fallbacks.
    public var symbolName: String {
        switch self {
        case .image: return "photo"
        case .pdf: return "doc.richtext"
        case .sheet: return "tablecells"
        case .document: return "doc.text"
        case .slides: return "rectangle.on.rectangle"
        case .audio: return "waveform"
        case .video: return "play.rectangle"
        case .page: return "globe"
        case .text: return "doc.plaintext"
        case .archive: return "archivebox"
        case .other: return "doc"
        }
    }

    /// Whether this kind supports random-access byte streaming via `fs.read_range`
    /// and `AVAssetResourceLoaderDelegate`.
    public var isStreamableMedia: Bool {
        self == .audio || self == .video
    }

    /// Whether this kind uses QuickLook on iOS for native document rendering.
    public func usesQuickLook(path: String) -> Bool {
        switch self {
        case .document, .slides:
            return true
        case .sheet:
            let ext = Self.fileExtension(for: path)
            return ext != "csv" && ext != "tsv"
        default:
            return false
        }
    }

    /// Whether this file is an SVG image (rendered sanitized without scripts).
    public static func isSVG(path: String, mime: String? = nil) -> Bool {
        if fileExtension(for: path) == "svg" { return true }
        if let mime = mime?.lowercased(), mime.hasPrefix("image/svg") { return true }
        return false
    }

    /// Whether this file is a delimited plain-text table (CSV/TSV).
    public static func isDelimitedTable(path: String, mime: String? = nil) -> Bool {
        let ext = fileExtension(for: path)
        if ext == "csv" || ext == "tsv" { return true }
        if let mime = mime?.lowercased() {
            if mime == "text/csv" || mime == "text/tab-separated-values" { return true }
        }
        return false
    }

    /// Lowercased extension without leading dot, or empty string when none.
    public static func fileExtension(for path: String) -> String {
        let name = ChatFilePolicy.basename(of: path)
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return String(name[name.index(after: dot)...]).lowercased()
    }

    /// Classifies a file from its path and optional server MIME type.
    public static func classify(path: String, mime: String? = nil) -> ChatFileKind {
        let ext = fileExtension(for: path)
        if let byExt = classifyExtension(ext) {
            return byExt
        }
        if let mime = mime?.lowercased().split(separator: ";").first.map({ $0.trimmingCharacters(in: .whitespaces) }),
           let byMime = classifyMime(mime)
        {
            return byMime
        }
        let base = ChatFilePolicy.basename(of: path)
        if extensionlessTextNames.contains(base) {
            return .text
        }
        return .other
    }

    /// Parses a server-provided `kind` string, falling back to `classify(path:mime:)`.
    public static func fromWire(_ wireKind: String, path: String, mime: String? = nil) -> ChatFileKind {
        if let parsed = ChatFileKind(rawValue: wireKind.lowercased()) {
            return parsed
        }
        return classify(path: path, mime: mime)
    }

    /// Best-effort MIME type from the file path when the server did not supply one.
    public static func defaultMime(for path: String) -> String {
        let ext = fileExtension(for: path)
        if let known = mimeByExtension[ext] {
            return known
        }
        let base = ChatFilePolicy.basename(of: path)
        if extensionlessTextNames.contains(base) {
            return "text/plain"
        }
        return "application/octet-stream"
    }

    private static func classifyExtension(_ ext: String) -> ChatFileKind? {
        guard !ext.isEmpty else { return nil }
        switch ext {
        case "pdf":
            return .pdf
        case "png", "jpg", "jpeg", "gif", "webp", "svg", "heic", "heif", "bmp", "tif", "tiff", "ico", "avif":
            return .image
        case "csv", "tsv", "xlsx", "xls", "ods", "numbers":
            return .sheet
        case "docx", "doc", "rtf", "odt", "pages":
            return .document
        case "pptx", "ppt", "odp", "key":
            return .slides
        case "mp3", "m4a", "wav", "aac", "aiff", "caf", "flac", "ogg", "opus":
            return .audio
        case "mp4", "mov", "m4v", "webm", "mkv":
            return .video
        case "html", "htm", "xhtml":
            return .page
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar":
            return .archive
        default:
            if textExtensions.contains(ext) {
                return .text
            }
            return nil
        }
    }

    private static func classifyMime(_ mime: String) -> ChatFileKind? {
        switch mime {
        case "application/pdf":
            return .pdf
        case "text/html", "application/xhtml+xml":
            return .page
        case "text/csv", "text/tab-separated-values",
             "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
             "application/vnd.ms-excel",
             "application/vnd.oasis.opendocument.spreadsheet":
            return .sheet
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
             "application/msword",
             "application/rtf", "text/rtf",
             "application/vnd.oasis.opendocument.text":
            return .document
        case "application/vnd.openxmlformats-officedocument.presentationml.presentation",
             "application/vnd.ms-powerpoint",
             "application/vnd.oasis.opendocument.presentation":
            return .slides
        case "application/zip", "application/x-tar", "application/gzip",
             "application/x-bzip2", "application/x-xz", "application/x-7z-compressed",
             "application/vnd.rar":
            return .archive
        case "application/json", "application/xml", "application/toml",
             "application/javascript", "application/x-yaml":
            return .text
        default:
            if mime.hasPrefix("image/") { return .image }
            if mime.hasPrefix("audio/") { return .audio }
            if mime.hasPrefix("video/") { return .video }
            if mime.hasPrefix("text/") { return .text }
            return nil
        }
    }

    private static let textExtensions: Set<String> = [
        "md", "markdown", "mdx", "txt", "log", "diff", "patch", "rst", "adoc", "tex", "org",
        "json", "jsonc", "jsonl", "yaml", "yml", "toml", "xml", "ini", "cfg", "conf",
        "sql", "graphql", "gql", "proto", "css", "scss", "sass", "less",
        "js", "mjs", "cjs", "jsx", "ts", "mts", "cts", "tsx",
        "swift", "rs", "go", "py", "rb", "php", "java", "kt", "kts", "scala",
        "c", "h", "cc", "cpp", "cxx", "hh", "hpp", "cs", "zig", "nim",
        "ex", "exs", "erl", "hrl", "hs", "ml", "mli", "clj", "cljs", "lua", "dart",
        "vue", "svelte", "astro", "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd",
        "mk", "cmake", "tf", "hcl", "nix", "vim", "el", "pl", "pm", "awk", "sed", "r",
    ]

    private static let extensionlessTextNames: Set<String> = [
        "Makefile", "Justfile", "justfile", "Dockerfile", "Containerfile",
        "Procfile", "Gemfile", "Rakefile", "Vagrantfile", "Brewfile",
        "LICENSE", "README", "CHANGELOG", "AUTHORS", "NOTICE", "COPYING",
    ]

    private static let mimeByExtension: [String: String] = [
        "pdf": "application/pdf",
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "svg": "image/svg+xml",
        "heic": "image/heic",
        "heif": "image/heif",
        "csv": "text/csv",
        "tsv": "text/tab-separated-values",
        "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "xls": "application/vnd.ms-excel",
        "ods": "application/vnd.oasis.opendocument.spreadsheet",
        "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "doc": "application/msword",
        "rtf": "application/rtf",
        "odt": "application/vnd.oasis.opendocument.text",
        "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        "ppt": "application/vnd.ms-powerpoint",
        "odp": "application/vnd.oasis.opendocument.presentation",
        "mp3": "audio/mpeg",
        "m4a": "audio/mp4",
        "wav": "audio/wav",
        "aac": "audio/aac",
        "aiff": "audio/aiff",
        "caf": "audio/x-caf",
        "flac": "audio/flac",
        "ogg": "audio/ogg",
        "opus": "audio/opus",
        "mp4": "video/mp4",
        "mov": "video/quicktime",
        "m4v": "video/x-m4v",
        "webm": "video/webm",
        "html": "text/html",
        "htm": "text/html",
        "xhtml": "application/xhtml+xml",
        "md": "text/markdown",
        "markdown": "text/markdown",
        "mdx": "text/markdown",
        "txt": "text/plain",
        "json": "application/json",
        "yaml": "text/yaml",
        "yml": "text/yaml",
        "toml": "application/toml",
        "xml": "application/xml",
        "zip": "application/zip",
        "tar": "application/x-tar",
        "gz": "application/gzip",
        "tgz": "application/gzip",
    ]
}

/// A file named or sent by an agent in chat.
/// Seam type shared between the side panel (`ChatTools`) and the viewers (`ChatFileViewer`,
/// `ChatFileThumbnail`, `ChatFileCard`). Fields mirror `SPEC-step2.md` §3.
public struct ChatFile: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let path: String
    public let kind: ChatFileKind
    public let mime: String
    public let size: Int?
    /// Unix timestamp in milliseconds when the agent named or sent this file.
    public let namedAt: Int64
    public let exists: Bool
    public let paneId: String
    public let hostId: String

    public init(
        id: String,
        title: String,
        path: String,
        kind: ChatFileKind,
        mime: String,
        size: Int? = nil,
        namedAt: Int64 = 0,
        exists: Bool = true,
        paneId: String,
        hostId: String
    ) {
        self.id = id
        self.title = title
        self.path = path
        self.kind = kind
        self.mime = mime
        self.size = size
        self.namedAt = namedAt
        self.exists = exists
        self.paneId = paneId
        self.hostId = hostId
    }

    /// Builds a `ChatFile` from a server `agent.files` item.
    public init(item: AgentFileItem, paneId: String, hostId: String) {
        self.id = item.id
        let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = trimmedTitle.isEmpty
            ? Self.displayTitle(fromFilename: ChatFilePolicy.basename(of: item.path))
            : trimmedTitle
        self.path = item.path
        self.kind = ChatFileKind.fromWire(item.kind, path: item.path, mime: item.mime)
        self.mime = item.mime.isEmpty ? ChatFileKind.defaultMime(for: item.path) : item.mime
        self.size = item.size.flatMap { Int(exactly: $0) }
        self.namedAt = item.namedUnixMs
        self.exists = item.exists
        self.paneId = paneId
        self.hostId = hostId
    }

    /// Builds a `ChatFile` from a path mentioned in a reply (used when `agent_files` is unavailable).
    public static func fromPath(
        _ path: String,
        title: String? = nil,
        size: Int? = nil,
        namedAt: Int64 = 0,
        exists: Bool = true,
        paneId: String,
        hostId: String
    ) -> ChatFile {
        let base = ChatFilePolicy.basename(of: path)
        let resolvedTitle = (title?.isEmpty == false) ? title! : Self.displayTitle(fromFilename: base)
        let mime = ChatFileKind.defaultMime(for: path)
        let kind = ChatFileKind.classify(path: path, mime: mime)
        return ChatFile(
            id: Self.stableID(paneId: paneId, path: path),
            title: resolvedTitle,
            path: path,
            kind: kind,
            mime: mime,
            size: size,
            namedAt: namedAt,
            exists: exists,
            paneId: paneId,
            hostId: hostId
        )
    }

    /// True when `path` is a secret, hidden/dotfile, traversal, or blocked system path that
    /// must never be listed on the start page, opened in a tab, or saved/shared.
    public static func isBlockedSecretOrHiddenPath(_ path: String, cwd: String? = nil) -> Bool {
        ChatFilePolicy.isBlockedChatFilePath(path, cwd: cwd)
    }

    /// Why `path` is never opened, in one sentence, or `nil` when it may be.
    public static func refusal(for path: String, cwd: String? = nil) -> String? {
        guard isBlockedSecretOrHiddenPath(path, cwd: cwd) else { return nil }
        do {
            _ = try ChatFilePolicy.validateRequest(rawPath: path, rawCwd: cwd, requiresLocalCwd: false)
        } catch let error as ChatFileError where error != .unsupportedFileType {
            return error.description
        } catch {}
        return ChatFileError.secretFileNotAllowed.description
    }

    /// Whether the text and image preview reads this file; any other is shown by the file viewer.
    public static func hasTextOrImagePreview(_ path: String) -> Bool {
        ChatFilePolicy.classifyFileType(path) != nil
    }

    public var filename: String {
        ChatFilePolicy.basename(of: path)
    }

    public var fileExtension: String {
        ChatFileKind.fileExtension(for: path)
    }

    public var namedDate: Date {
        Date(timeIntervalSince1970: Double(namedAt) / 1000.0)
    }

    /// Stable identifier for the same path in the same conversation.
    public static func stableID(paneId: String, path: String) -> String {
        "\(paneId)::\(path)"
    }

    /// Clean human-readable title from a filename (drops known document extensions, keeps code filenames).
    public static func displayTitle(fromFilename filename: String) -> String {
        guard !filename.isEmpty else { return "Untitled" }
        let kind = ChatFileKind.classify(path: filename)
        switch kind {
        case .pdf, .document, .slides, .sheet, .audio, .video, .image:
            if let dot = filename.lastIndex(of: "."), dot != filename.startIndex {
                let stem = String(filename[..<dot])
                    .replacingOccurrences(of: "_", with: " ")
                    .replacingOccurrences(of: "-", with: " ")
                    .trimmingCharacters(in: .whitespaces)
                if !stem.isEmpty {
                    return stem.prefix(1).uppercased() + stem.dropFirst()
                }
            }
            return filename
        default:
            return filename
        }
    }

    /// Subtitle for a reply card: e.g. `"PDF, 2 pages"`, `"Video, 0:42"`, `"Table, 42 KB"`, `"PDF"`.
    public func cardSubtitle(pageCount: Int? = nil, durationSeconds: Double? = nil) -> String {
        var parts = [kind.displayLabel]
        if let pages = pageCount, pages > 0 {
            parts.append(pages == 1 ? "1 page" : "\(pages) pages")
        } else if let duration = durationSeconds, duration.isFinite, duration > 0 {
            parts.append(Self.formattedDuration(duration))
        } else if let size, size > 0 {
            parts.append(ChatPreviewFooter.formatBytes(size))
        } else if !exists {
            parts.append("Moved or deleted")
        }
        return parts.joined(separator: ", ")
    }

    /// Subtitle for a "Made in this chat" start-page tile: e.g. `"PDF, today"`, `"Table, yesterday"`, `"Video, 0:42, Thursday"`.
    public func startPageSubtitle(
        durationSeconds: Double? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        var parts = [kind.displayLabel]
        if let duration = durationSeconds, duration.isFinite, duration > 0 {
            parts.append(Self.formattedDuration(duration))
        }
        if namedAt > 0 {
            parts.append(Self.relativeDayLabel(for: namedDate, now: now, calendar: calendar))
        }
        return parts.joined(separator: ", ")
    }

    public static func formattedDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    public static func relativeDayLabel(
        for date: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return "today"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday)
        {
            return "yesterday"
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days > 1 && days < 7 {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "EEEE"
            return formatter.string(from: date)
        }
        return ChatPromptFormatting.dayGroupTitle(for: date, now: now, calendar: calendar)
    }

    // MARK: - Fallback extraction when `agent_files` is unavailable

    /// Extracts safe local file references named in an agent's reply markdown.
    /// Used as the client-side fallback when the connected host does not advertise `agent_files`,
    /// and to render reply file cards for rich document/media files mentioned in a reply.
    ///
    /// Deduplicates by normalized path (newest mention wins). Never emits URLs, secrets,
    /// dotfiles, path traversals, or blocked system paths.
    public static func extractFromReply(
        text: String,
        paneId: String,
        hostId: String,
        namedAt: Int64 = 0,
        cwd: String = ""
    ) -> [ChatFile] {
        guard !text.isEmpty else { return [] }
        var orderedPaths: [String] = []
        var titlesByPath: [String: String] = [:]
        var seen: Set<String> = []

        func record(rawPath: String, label: String?) {
            guard let clean = normalizeCandidatePath(rawPath, cwd: cwd) else { return }
            if seen.contains(clean) {
                orderedPaths.removeAll { $0 == clean }
            } else {
                seen.insert(clean)
            }
            orderedPaths.append(clean)
            if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines),
               !label.isEmpty,
               label != clean,
               !label.contains("/")
            {
                titlesByPath[clean] = label
            }
        }

        // 1. Markdown links & images: [label](target) or ![alt](target)
        let nsText = text as NSString
        if let regex = Self.markdownLinkRegex {
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches {
                let label = match.range(at: 1).location != NSNotFound
                    ? nsText.substring(with: match.range(at: 1))
                    : nil
                let target = match.range(at: 2).location != NSNotFound
                    ? nsText.substring(with: match.range(at: 2))
                    : ""
                record(rawPath: target, label: label)
            }
        }

        // 2. Standalone paths/filenames with supported extensions (including PDF, Office, media, SVG, archives).
        if let regex = Self.pathTokenRegex {
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches {
                let token = nsText.substring(with: match.range(at: 1))
                record(rawPath: token, label: nil)
            }
        }

        return orderedPaths.reversed().map { path in
            ChatFile.fromPath(
                path,
                title: titlesByPath[path],
                namedAt: namedAt,
                paneId: paneId,
                hostId: hostId
            )
        }
    }

    /// Extracts the "Made in this chat" file list from loaded transcript turns when the server
    /// does not advertise `agent_files` (`SPEC-step2.md` §2–3).
    ///
    /// Only inspects agent `.reply` items — never user prompts, thinking, or tool steps.
    /// Deduplicates by normalized path (newest mention wins) and returns newest first.
    public static func extractFromTurns(
        _ turns: [TranscriptTurn],
        paneId: String,
        hostId: String,
        cwd: String = "",
        limit: Int = 50
    ) -> [ChatFile] {
        guard limit > 0 else { return [] }
        var byPath: [String: (file: ChatFile, order: Int)] = [:]
        var seq = 0

        for turn in turns {
            let namedAt = Int64(clamping: turn.startMs)
            for item in turn.items {
                guard case .reply(_, let text, _) = item else { continue }
                let replyFiles = extractFromReply(
                    text: text,
                    paneId: paneId,
                    hostId: hostId,
                    namedAt: namedAt,
                    cwd: cwd
                )
                for file in replyFiles.reversed() {
                    seq += 1
                    byPath[file.path] = (file: file, order: seq)
                }
            }
        }

        return Array(
            byPath.values
                .sorted { lhs, rhs in
                    if lhs.file.namedAt != rhs.file.namedAt {
                        return lhs.file.namedAt > rhs.file.namedAt
                    }
                    return lhs.order > rhs.order
                }
                .prefix(limit)
                .map(\.file)
        )
    }

    private static let markdownLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"!?\[([^\]]*)\]\(([^)\s]+)\)"#
    )

    private static let pathTokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:^|[\s(`"'\[({])((?:\/|\.?\.\/)?(?:[A-Za-z0-9._-]+\/)*[A-Za-z0-9._-]+\.(?:pdf|xlsx|xls|ods|numbers|csv|tsv|docx|doc|rtf|odt|pages|pptx|ppt|odp|key|mp3|m4a|wav|aac|flac|ogg|opus|mp4|mov|m4v|webm|svg|png|jpg|jpeg|gif|webp|html|htm|zip|tar|gz|tgz))(?=[\s)`"'\]}),;:!?]|$)"#,
        options: [.caseInsensitive]
    )

    static func normalizeCandidatePath(_ raw: String, cwd: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<"), s.hasSuffix(">"), s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        }
        guard !s.isEmpty, s.utf8.count <= ChatFilePolicy.maxPathBytes else { return nil }
        guard !ChatFilePolicy.hasControlOrBidiChars(s) else { return nil }
        let lower = s.lowercased()
        if s.contains("://")
            || lower.hasPrefix("data:")
            || lower.hasPrefix("mailto:")
            || lower.hasPrefix("javascript:")
            || lower.hasPrefix("file:")
            || lower.hasPrefix("http:")
            || lower.hasPrefix("https:")
            || s.hasPrefix("~")
            || s.hasPrefix("#")
            || s.contains("\\")
            || ChatFilePolicy.isWindowsDrivePath(s)
            || s.hasSuffix("/")
            || ChatFilePolicy.hasDotDotSegment(s)
        {
            return nil
        }
        if let hash = s.firstIndex(of: "#") { s = String(s[..<hash]) }
        if let query = s.firstIndex(of: "?") { s = String(s[..<query]) }
        guard !s.isEmpty else { return nil }
        let isRelative = !s.hasPrefix("/")
        let clean = ChatFilePolicy.cleanPOSIXPath(s)
        guard clean != ".", clean != "/", clean != "..", !clean.hasPrefix("../") else { return nil }
        do {
            try ChatFilePolicy.checkSafety(cleanPath: clean, cleanCwd: cwd, isRelative: isRelative)
        } catch {
            return nil
        }
        return clean
    }
}

/// One floating control reported by `ChatFileViewer` to the side panel (`SPEC-step2.md` §3).
public struct ViewerControl: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    /// SF Symbol name for the control button (or empty string for text-only pills like `"1 of 2"`).
    public let icon: String
    /// Optional short readout value shown alongside or instead of the icon (e.g. `"1 of 2"`, `"125%"`, `"1.5×"`).
    public let value: String?
    public let disabled: Bool
    public let run: @MainActor @Sendable () -> Void

    public init(
        id: String,
        label: String,
        icon: String,
        value: String? = nil,
        disabled: Bool = false,
        run: @escaping @MainActor @Sendable () -> Void
    ) {
        self.id = id
        self.label = label
        self.icon = icon
        self.value = value
        self.disabled = disabled
        self.run = run
    }

    public static func == (lhs: ViewerControl, rhs: ViewerControl) -> Bool {
        lhs.id == rhs.id
            && lhs.label == rhs.label
            && lhs.icon == rhs.icon
            && lhs.value == rhs.value
            && lhs.disabled == rhs.disabled
    }
}
