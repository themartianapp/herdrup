import Foundation

/// Content classification for files shown in the Chat tools Preview tab (3C).
/// Browser navigation controls belong strictly to HTML previews; Markdown, source code,
/// and images use the quiet contextual footer instead.
public enum ChatPreviewKind: Equatable, Sendable {
    case html
    case markdown
    case image
    case source

    public static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif"]

    public static func classify(path: String) -> ChatPreviewKind {
        let ext = Self.fileExtension(for: path)
        switch ext {
        case "htm", "html":
            return .html
        case "markdown", "md", "mdx":
            return .markdown
        default:
            return imageExtensions.contains(ext) ? .image : .source
        }
    }

    public static func fileExtension(for path: String) -> String {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return name[name.index(after: dot)...].lowercased()
    }

    /// Only HTML previews show browser controls (reload, URL pill, source toggle, and
    /// iPad/desktop viewport toggle).
    public var showsBrowserBar: Bool { self == .html }

    /// The phone/desktop viewport toggle is shown only for HTML previews on wide (non-phone)
    /// devices when the panel is wide enough to narrow. On iPhone it is always hidden.
    public func showsViewportToggle(isPhone: Bool, canNarrow: Bool) -> Bool {
        self == .html && !isPhone && canNarrow
    }
}

/// Quiet contextual footer metadata strings for each preview content type (3C).
public enum ChatPreviewFooter {
    public static func htmlStatus(isPhone: Bool, isPhoneViewport: Bool, isRaw: Bool) -> String {
        if isRaw { return "HTML · Source" }
        if isPhone { return "HTML · Live preview" }
        return isPhoneViewport ? "HTML · Phone (375pt)" : "HTML · Full width"
    }

    public static func markdownStatus(text: String) -> String {
        let words = text.split { $0.isWhitespace || $0.isNewline }.count
        return "Markdown · \(words) \(words == 1 ? "word" : "words")"
    }

    public static func sourceStatus(path: String, text: String) -> String {
        let label = languageLabel(for: path)
        let lines = text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count
        return "\(label) · \(lines) \(lines == 1 ? "line" : "lines")"
    }

    public static func imageStatus(path: String, pixelWidth: Int?, pixelHeight: Int?, byteCount: Int) -> String {
        let ext = ChatPreviewKind.fileExtension(for: path)
        let type = ext.isEmpty ? "Image" : ext.uppercased()
        var parts = [type]
        if let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 {
            parts.append("\(w)×\(h)")
        }
        if byteCount > 0 {
            parts.append(formatBytes(byteCount))
        }
        return parts.joined(separator: " · ")
    }

    public static func languageLabel(for path: String) -> String {
        let ext = ChatPreviewKind.fileExtension(for: path)
        switch ext {
        case "swift": return "Swift"
        case "ts", "tsx": return "TypeScript"
        case "js", "jsx", "mjs", "cjs": return "JavaScript"
        case "py": return "Python"
        case "rs": return "Rust"
        case "go": return "Go"
        case "json": return "JSON"
        case "css", "scss": return "CSS"
        case "yml", "yaml": return "YAML"
        case "toml": return "TOML"
        case "sh", "bash", "zsh": return "Shell"
        case "sql": return "SQL"
        case "c", "h": return "C"
        case "cc", "cpp", "cxx", "hpp": return "C++"
        case "java": return "Java"
        case "kt", "kts": return "Kotlin"
        case "rb": return "Ruby"
        case "xml": return "XML"
        case "html", "htm": return "HTML"
        case "md", "markdown", "mdx": return "Markdown"
        case "": return "Text"
        default: return ext.uppercased()
        }
    }

    public static func formatBytes(_ count: Int) -> String {
        if count < 1024 { return "\(count) B" }
        let kb = Double(count) / 1024.0
        if kb < 1024 {
            return kb < 10 ? String(format: "%.1f KB", kb) : "\(Int(kb.rounded())) KB"
        }
        let mb = kb / 1024.0
        return String(format: "%.1f MB", mb)
    }
}

/// Date group headers and compact relative ages for Prompt History (4A).
public enum ChatPromptFormatting {
    public static func dayGroupTitle(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return "Today"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = sameYear ? "MMM d" : "MMM d, yyyy"
        return formatter.string(from: date)
    }

    public static func compactAge(for date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 30 { return "\(days)d" }
        let months = days / 30
        if months < 12 { return "\(months)mo" }
        return "\(days / 365)y"
    }
}

/// Display layout for the Chat tools Files tab (5C).
public enum ChatFilesViewMode: String, CaseIterable, Equatable, Sendable {
    case grid = "Grid"
    case list = "List"
}
