import Foundation

// Seam file owned by the viewers helper (SPEC-step2.md §3).
// Minimal definitions for the side panel; on merge the viewers helper's copy wins.

/// Coarse file category shared between server (`agent.files`) and app viewers.
public enum ChatFileKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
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

    public static func infer(path: String, mime: String? = nil) -> ChatFileKind {
        let ext = Self.fileExtension(for: path)
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "svg":
            return .image
        case "pdf":
            return .pdf
        case "csv", "tsv", "xlsx", "xls", "ods", "numbers":
            return .sheet
        case "doc", "docx", "odt", "rtf", "pages":
            return .document
        case "ppt", "pptx", "odp", "key":
            return .slides
        case "mp3", "m4a", "wav", "ogg", "opus", "flac", "aac", "aiff":
            return .audio
        case "mp4", "mov", "m4v", "webm", "mkv", "avi":
            return .video
        case "html", "htm":
            return .page
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar":
            return .archive
        case "md", "mdx", "markdown", "txt", "rst", "adoc", "tex", "json", "jsonc", "jsonl",
             "yaml", "yml", "toml", "ini", "xml", "css", "scss", "sass", "less",
             "swift", "rs", "go", "py", "rb", "php", "java", "kt", "kts", "scala",
             "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs", "vue", "svelte", "astro",
             "c", "h", "cc", "cpp", "cxx", "hh", "hpp", "cs", "zig", "nim",
             "sh", "bash", "zsh", "fish", "sql", "graphql", "proto", "diff", "patch", "log":
            return .text
        default:
            break
        }
        if let mime = mime?.lowercased() {
            if mime.hasPrefix("image/") { return .image }
            if mime == "application/pdf" { return .pdf }
            if mime.hasPrefix("audio/") { return .audio }
            if mime.hasPrefix("video/") { return .video }
            if mime == "text/html" { return .page }
            if mime == "text/csv" || mime.contains("spreadsheet") || mime.contains("excel") { return .sheet }
            if mime.contains("wordprocessing") || mime == "application/msword" || mime == "application/rtf" { return .document }
            if mime.contains("presentation") || mime.contains("powerpoint") { return .slides }
            if mime.contains("zip") || mime.contains("tar") || mime.contains("gzip") { return .archive }
            if mime.hasPrefix("text/") || mime == "application/json" { return .text }
        }
        return .other
    }

    public static func inferMime(path: String) -> String {
        switch fileExtension(for: path) {
        case "pdf": return "application/pdf"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "html", "htm": return "text/html"
        case "csv": return "text/csv"
        case "tsv": return "text/tab-separated-values"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "wav": return "audio/wav"
        case "ogg", "opus": return "audio/ogg"
        case "flac": return "audio/flac"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "zip": return "application/zip"
        case "json": return "application/json"
        case "md", "markdown": return "text/markdown"
        case "txt": return "text/plain"
        default: return "application/octet-stream"
        }
    }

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

    public var systemImage: String {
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

    private static func fileExtension(for path: String) -> String {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return name[name.index(after: dot)...].lowercased()
    }
}

/// One file produced or named by an agent in a chat conversation (SPEC-step2.md §2–3).
public struct ChatFile: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let path: String
    public let kind: ChatFileKind
    public let mime: String
    public let size: Int?
    public let namedAt: UInt64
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
        namedAt: UInt64,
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
}

/// One floating bottom-bar control exposed by an active `ChatFileViewer` (SPEC-step2.md §3).
public struct ViewerControl: Identifiable, Sendable {
    public let id: String
    public let label: String
    public let icon: String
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
}
