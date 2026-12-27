import Foundation

// MARK: - Wire models (`agent.files`, `agent.files_changed`, `pane.tool_requested`)

/// Raw server item from `agent.files` (`SPEC-step2.md` §2).
public struct AgentFileWireItem: Decodable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let path: String
    public let kind: ChatFileKind
    public let mime: String
    public let size: Int?
    public let namedUnixMs: UInt64
    public let exists: Bool

    enum CodingKeys: String, CodingKey {
        case id, title, path, kind, mime, size, exists
        case namedUnixMs = "named_unix_ms"
    }

    public func chatFile(paneId: String, hostId: String) -> ChatFile {
        ChatFile(
            id: id,
            title: title.isEmpty ? SidePanelTab.fallbackTitle(for: path) : title,
            path: path,
            kind: kind,
            mime: mime,
            size: size,
            namedAt: namedUnixMs,
            exists: exists,
            paneId: paneId,
            hostId: hostId
        )
    }
}

/// One page returned by `agent.files`.
public struct AgentFilesPage: Equatable, Sendable {
    public let files: [ChatFile]
    public let revision: UInt64
    public let before: String?

    public init(files: [ChatFile], revision: UInt64, before: String? = nil) {
        self.files = files
        self.revision = revision
        self.before = before
    }
}

struct AgentFilesParams: Encodable {
    let target: String
    let before: String?
    let limit: Int?
}

struct AgentFilesWireResult: Decodable {
    let files: [AgentFileWireItem]
    let revision: UInt64
    let before: String?
}

/// Notification pushed on `agent.files_changed`.
public struct AgentFilesChangedEvent: Decodable, Equatable, Sendable {
    public let paneID: String
    public let revision: UInt64

    enum CodingKeys: String, CodingKey {
        case paneID = "pane_id"
        case revision
    }

    public init(paneID: String, revision: UInt64) {
        self.paneID = paneID
        self.revision = revision
    }
}

/// Notification pushed on `pane.tool_requested` when an agent asks the app to open a tab.
public struct PaneToolRequestEvent: Decodable, Equatable, Sendable {
    public let paneID: String?
    public let tool: String?
    public let path: String?
    public let url: String?
    public let title: String?
    public let mime: String?

    enum CodingKeys: String, CodingKey {
        case paneID = "pane_id"
        case tool, path, url, title, mime
    }

    public init(paneID: String? = nil, tool: String? = nil, path: String? = nil, url: String? = nil, title: String? = nil, mime: String? = nil) {
        self.paneID = paneID
        self.tool = tool
        self.path = path
        self.url = url
        self.title = title
        self.mime = mime
    }
}

/// Decoded event line for `agent.files_changed` and `pane.tool_requested` subscriptions.
public enum SidePanelStreamLine: Sendable, Equatable {
    case started
    case filesChanged(AgentFilesChangedEvent)
    case toolRequested(PaneToolRequestEvent)
    case other

    public static func decode(_ line: String) throws -> SidePanelStreamLine {
        let data = Data(line.utf8)
        let decoder = JSONDecoder()
        if let failure = try? decoder.decode(ErrorEnvelope.self, from: data) { throw failure.error }
        guard let probe = try? decoder.decode(Probe.self, from: data) else { return .other }
        if probe.result?.type == "subscription_started" { return .started }
        guard let rawEvent = probe.event else { return .other }
        let normalized = rawEvent.replacingOccurrences(of: ".", with: "_")
        if normalized == "agent_files_changed",
           let event = try? decoder.decode(FilesPayload.self, from: data).data {
            return .filesChanged(event)
        }
        if normalized == "pane_tool_requested",
           let event = try? decoder.decode(ToolPayload.self, from: data).data {
            return .toolRequested(event)
        }
        return .other
    }

    private struct Probe: Decodable {
        struct Result: Decodable { let type: String? }
        let event: String?
        let result: Result?
    }

    private struct FilesPayload: Decodable {
        let data: AgentFilesChangedEvent
    }

    private struct ToolPayload: Decodable {
        let data: PaneToolRequestEvent
    }
}

// MARK: - Side panel tabs & state

/// Height detent for the iPhone sheet presentation (half or full height).
public enum SidePanelSheetDetent: String, Codable, Equatable, Hashable, Sendable {
    case half
    case full
}

/// One open item in the side panel's single tab row.
public enum SidePanelTab: Identifiable, Equatable, Hashable, Sendable {
    case file(ChatFile)
    case browser
    case files
    case prompts
    case terminal

    public var id: String {
        switch self {
        case .file(let file): return "file:\(file.id)"
        case .browser: return "tool:browser"
        case .files: return "tool:files"
        case .prompts: return "tool:prompts"
        case .terminal: return "tool:terminal"
        }
    }

    public var title: String {
        switch self {
        case .file(let file):
            let trimmed = file.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? Self.fallbackTitle(for: file.path) : trimmed
        case .browser: return "Browser"
        case .files: return "Files"
        case .prompts: return "Your messages"
        case .terminal: return "Terminal"
        }
    }

    public var systemImage: String {
        switch self {
        case .file(let file): return file.kind.systemImage
        case .browser: return "globe"
        case .files: return "folder"
        case .prompts: return "clock.arrow.circlepath"
        case .terminal: return "terminal"
        }
    }

    public var file: ChatFile? {
        if case .file(let file) = self { return file }
        return nil
    }

    /// Maps back to the legacy `ChatTool` category for compatibility with existing terminal/memory hooks.
    public var legacyTool: ChatTool {
        switch self {
        case .file, .browser: return .preview
        case .files: return .files
        case .prompts: return .prompts
        case .terminal: return .terminal
        }
    }

    public static func fallbackTitle(for path: String) -> String {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return name.isEmpty ? "File" : name
    }
}

/// Active surface inside the side panel: either the "Made in this chat" start page (`+`) or an open tab.
public enum SidePanelSelection: Equatable, Hashable, Sendable {
    case startPage
    case tab(String)
}

/// Complete state of one agent's side panel (tabs, active selection, open/closed, width, sheet height).
public struct SidePanelState: Equatable, Sendable {
    public static let defaultMaxTabs = 12

    public var isOpen: Bool
    public var tabs: [SidePanelTab]
    public var selection: SidePanelSelection
    public var isFullSize: Bool
    public var width: Double?
    public var phoneDetent: SidePanelSheetDetent
    public let maxTabs: Int
    /// Pending URL requested for the Browser tab (e.g. from `pane.tool_requested`).
    public var browserRequestedURL: String?
    /// Non-nil when the Browser tab was opened by an agent so the user always sees it (`SPEC-step3-4` §3.3).
    public var browserOpenedByAgent: String?

    public init(
        isOpen: Bool = false,
        tabs: [SidePanelTab] = [],
        selection: SidePanelSelection = .startPage,
        isFullSize: Bool = false,
        width: Double? = nil,
        phoneDetent: SidePanelSheetDetent = .half,
        maxTabs: Int = defaultMaxTabs,
        browserRequestedURL: String? = nil,
        browserOpenedByAgent: String? = nil
    ) {
        self.isOpen = isOpen
        self.tabs = tabs
        self.selection = selection
        self.isFullSize = isFullSize
        self.width = width
        self.phoneDetent = phoneDetent
        self.maxTabs = max(1, maxTabs)
        self.browserRequestedURL = browserRequestedURL
        self.browserOpenedByAgent = browserOpenedByAgent
    }

    /// Currently active tab, or `nil` when on the start page.
    public var activeTab: SidePanelTab? {
        guard case .tab(let id) = selection else { return nil }
        return tabs.first { $0.id == id }
    }

    public var isStartPage: Bool {
        if case .startPage = selection { return true }
        return activeTab == nil
    }

    /// Opens a file tab (reusing an existing tab with the same `id` or `path`) and activates it.
    public mutating func openFile(_ file: ChatFile) {
        let newTab = SidePanelTab.file(file)
        if let idx = tabs.firstIndex(where: { existing in
            if case .file(let f) = existing {
                return f.id == file.id || f.path == file.path
            }
            return false
        }) {
            tabs[idx] = newTab
        } else {
            appendTab(newTab)
        }
        selection = .tab(newTab.id)
        isOpen = true
    }

    /// Opens a built-in tool tab (`files`, `prompts`, `terminal`) or activates the last file tab / start page for `.preview`.
    public mutating func openTool(_ tool: ChatTool) {
        switch tool {
        case .preview:
            if let existing = tabs.last(where: { $0.file != nil }) {
                selection = .tab(existing.id)
            } else {
                selection = .startPage
            }
            isOpen = true
        case .files:
            openBuiltIn(.files)
        case .prompts:
            openBuiltIn(.prompts)
        case .terminal:
            openBuiltIn(.terminal)
        }
    }

    /// Opens the "Made in this chat" start page (`+`).
    public mutating func openStartPage() {
        selection = .startPage
        isOpen = true
    }

    /// Activates an already-open tab by ID.
    public mutating func selectTab(_ id: String) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        selection = .tab(id)
        isOpen = true
    }

    /// Closes one tab. If it was active, selects the neighbor tab (next, then previous), or `.startPage` if empty.
    public mutating func closeTab(_ id: String) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let wasActive = (selection == .tab(id))
        tabs.remove(at: idx)
        guard wasActive else { return }
        if tabs.isEmpty {
            selection = .startPage
        } else {
            let nextIndex = min(idx, tabs.count - 1)
            selection = .tab(tabs[nextIndex].id)
        }
    }

    /// Cycles to the next open tab (wrapping around). Returns `true` if selection changed.
    @discardableResult
    public mutating func selectNextTab() -> Bool {
        guard !tabs.isEmpty else { return false }
        if case .tab(let id) = selection, let idx = tabs.firstIndex(where: { $0.id == id }) {
            let next = tabs[(idx + 1) % tabs.count]
            guard next.id != id else { return false }
            selection = .tab(next.id)
            return true
        }
        selection = .tab(tabs[0].id)
        return true
    }

    /// Cycles to the previous open tab (wrapping around). Returns `true` if selection changed.
    @discardableResult
    public mutating func selectPreviousTab() -> Bool {
        guard !tabs.isEmpty else { return false }
        if case .tab(let id) = selection, let idx = tabs.firstIndex(where: { $0.id == id }) {
            let prev = tabs[(idx - 1 + tabs.count) % tabs.count]
            guard prev.id != id else { return false }
            selection = .tab(prev.id)
            return true
        }
        selection = .tab(tabs[tabs.count - 1].id)
        return true
    }

    /// Explicitly closes the panel while keeping open tabs, active selection, width and sheet detent remembered.
    public mutating func closePanel() {
        isOpen = false
        isFullSize = false
    }

    /// Reopens the panel on the remembered tab (or start page if none).
    public mutating func reopenPanel() {
        if case .tab(let id) = selection, !tabs.contains(where: { $0.id == id }) {
            selection = tabs.last.map { .tab($0.id) } ?? .startPage
        }
        isOpen = true
    }

    /// Opens the live Browser tab (Step 4, herdrup#1554), optionally seeded with a URL and agent attribution.
    public mutating func openBrowser(url: String? = nil, openedByAgent: String? = nil) {
        if let trimmed = url?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            browserRequestedURL = trimmed
        }
        browserOpenedByAgent = openedByAgent
        openBuiltIn(.browser)
    }

    /// Clears the visible "Opened by <agent>" banner once dismissed or superseded by manual navigation.
    public mutating func clearBrowserAgentBanner() {
        browserOpenedByAgent = nil
    }

    /// Applies an agent-initiated `pane.tool_requested` event.
    public mutating func applyToolRequest(_ event: PaneToolRequestEvent, paneId: String, hostId: String, agentName: String? = nil, nowMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)) {
        if event.tool?.lowercased() == "browser" {
            let requestedURL = event.url?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayAgent = agentName?.trimmingCharacters(in: .whitespacesAndNewlines)
            openBrowser(
                url: (requestedURL?.isEmpty == false) ? requestedURL : nil,
                openedByAgent: (displayAgent?.isEmpty == false) ? displayAgent : "agent"
            )
            return
        }
        if let rawPath = event.path?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty {
            let kind = ChatFileKind.infer(path: rawPath, mime: event.mime)
            let mime = event.mime ?? ChatFileKind.inferMime(path: rawPath)
            let title = event.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let file = ChatFile(
                id: ChatFileFallbackExtractor.stableID(paneId: paneId, path: rawPath),
                title: (title?.isEmpty == false ? title! : SidePanelTab.fallbackTitle(for: rawPath)),
                path: rawPath,
                kind: kind,
                mime: mime,
                size: nil,
                namedAt: nowMs,
                exists: true,
                paneId: paneId,
                hostId: hostId
            )
            openFile(file)
            return
        }
        switch event.tool?.lowercased() {
        case "terminal":
            openBuiltIn(.terminal)
        case "files":
            openBuiltIn(.files)
        case "prompts", "messages":
            openBuiltIn(.prompts)
        case "start", "home":
            openStartPage()
        case "preview":
            openTool(.preview)
        default:
            break
        }
    }

    private mutating func openBuiltIn(_ tab: SidePanelTab) {
        if !tabs.contains(tab) {
            appendTab(tab)
        }
        selection = .tab(tab.id)
        isOpen = true
    }

    private mutating func appendTab(_ tab: SidePanelTab) {
        tabs.append(tab)
        while tabs.count > maxTabs {
            if let evictIdx = tabs.firstIndex(where: { .tab($0.id) != selection && $0.id != tab.id }) {
                tabs.remove(at: evictIdx)
            } else {
                tabs.removeFirst()
            }
        }
    }
}

// MARK: - Per-agent memory store

/// Bounded, in-memory LRU store remembering each agent's side panel tabs, active selection,
/// width, sheet detent and open/closed state during one app run (`SPEC-step2.md` §4).
public struct SidePanelMemoryStore: Equatable, Sendable {
    public struct RestoreResult: Equatable, Sendable {
        public let state: SidePanelState
        /// True when the panel should appear visibly immediately (wide/docked layout and remembered open).
        public let shouldShow: Bool

        public init(state: SidePanelState, shouldShow: Bool) {
            self.state = state
            self.shouldShow = shouldShow
        }
    }

    public let maxEntries: Int
    private var entries: [ChatToolsAgentKey: SidePanelState] = [:]
    private var order: [ChatToolsAgentKey] = []

    public init(maxEntries: Int = 64) {
        self.maxEntries = max(1, maxEntries)
    }

    public var count: Int { entries.count }

    public func state(for key: ChatToolsAgentKey) -> SidePanelState? {
        entries[key]
    }

    /// Saves the user's current panel state for `key`.
    public mutating func save(_ state: SidePanelState, for key: ChatToolsAgentKey) {
        entries[key] = state
        touch(key)
        while entries.count > maxEntries, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    /// Restores the remembered panel state for `key`.
    /// On narrow/phone screens (`canDockSideBySide == false`), the sheet is not auto-presented
    /// (`shouldShow == false`, `state.isOpen == false`), while tabs, selection, width and detent
    /// are preserved for when the user opens the panel.
    public mutating func restore(
        for key: ChatToolsAgentKey,
        canDockSideBySide: Bool
    ) -> RestoreResult {
        guard var saved = entries[key] else {
            return RestoreResult(state: SidePanelState(), shouldShow: false)
        }
        touch(key)
        let shouldShow = canDockSideBySide && saved.isOpen
        if !canDockSideBySide {
            saved.isOpen = false
            saved.isFullSize = false
        }
        return RestoreResult(state: saved, shouldShow: shouldShow)
    }

    public mutating func prune(
        machine: String,
        livePaneIDs: Set<String>,
        keeping protectedPaneID: String? = nil
    ) {
        let stale = entries.keys.filter { key in
            key.machine == machine
                && key.paneID != protectedPaneID
                && !livePaneIDs.contains(key.paneID)
        }
        for key in stale {
            remove(key)
        }
    }

    public mutating func remove(_ key: ChatToolsAgentKey) {
        entries.removeValue(forKey: key)
        order.removeAll { $0 == key }
    }

    private mutating func touch(_ key: ChatToolsAgentKey) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }
}

// MARK: - Fallback "Made in this chat" list extraction

/// Extracts the "Made in this chat" file list from loaded transcript turns when the server
/// does not advertise `agent_files` (`SPEC-step2.md` §2–3).
///
/// Rules:
/// - Only inspects agent `.reply` items — never user prompts, never `.work` thoughts or tool steps.
/// - One item per normalized path; the newest mention wins.
/// - Returned newest first, with stable IDs for the same path in the same conversation.
public enum ChatFileFallbackExtractor {
    private static let richExtensions: Set<String> = [
        "pdf", "png", "jpg", "jpeg", "gif", "webp", "heic", "svg",
        "csv", "tsv", "xlsx", "xls", "ods",
        "doc", "docx", "odt", "rtf",
        "ppt", "pptx", "odp",
        "mp3", "m4a", "wav", "ogg", "opus", "flac", "aac",
        "mp4", "mov", "m4v", "webm", "mkv",
        "html", "htm", "zip", "tar", "gz", "tgz", "7z",
        "md", "mdx", "markdown", "txt", "json", "yaml", "yml", "toml", "xml",
        "swift", "rs", "ts", "tsx", "js", "jsx", "py", "go", "rb", "sh", "css", "sql",
    ]

    public static func stableID(paneId: String, path: String) -> String {
        // Deterministic FNV-1a 64-bit hash so IDs are stable across runs and processes.
        var hash: UInt64 = 14695981039346656037
        for byte in "\(paneId)\0\(path)".utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "f-%016llx", hash)
    }

    public static func extract(
        from turns: [TranscriptTurn],
        paneId: String,
        hostId: String,
        limit: Int = 50
    ) -> [ChatFile] {
        guard limit > 0 else { return [] }
        // Collect mentions in chronological order; later mentions overwrite earlier ones so newest wins.
        var byPath: [String: (file: ChatFile, order: Int)] = [:]
        var seq = 0

        for turn in turns {
            let turnTime = turn.startMs
            for item in turn.items {
                guard case .reply(_, let text, _) = item else { continue }
                let mentions = extractMentions(from: text)
                for mention in mentions {
                    seq += 1
                    let kind = ChatFileKind.infer(path: mention.path)
                    let mime = ChatFileKind.inferMime(path: mention.path)
                    let title = displayTitle(label: mention.label, path: mention.path)
                    let file = ChatFile(
                        id: stableID(paneId: paneId, path: mention.path),
                        title: title,
                        path: mention.path,
                        kind: kind,
                        mime: mime,
                        size: nil,
                        namedAt: turnTime,
                        exists: true,
                        paneId: paneId,
                        hostId: hostId
                    )
                    byPath[mention.path] = (file: file, order: seq)
                }
            }
        }

        let sorted = byPath.values
            .sorted { lhs, rhs in
                if lhs.file.namedAt != rhs.file.namedAt {
                    return lhs.file.namedAt > rhs.file.namedAt
                }
                return lhs.order > rhs.order
            }
            .prefix(limit)
            .map(\.file)
        return Array(sorted)
    }

    private struct Mention {
        let path: String
        let label: String?
    }

    private static func extractMentions(from text: String) -> [Mention] {
        var results: [Mention] = []
        var seenInReply: Set<String> = []

        func record(_ rawPath: String, label: String? = nil) {
            guard let normalized = normalizeLocalPath(rawPath) else { return }
            if seenInReply.insert(normalized).inserted {
                results.append(Mention(path: normalized, label: label))
            }
        }

        // 1. Markdown images and links: ![alt](target) and [label](target)
        let nsText = text as NSString
        if let regex = markdownLinkRegex {
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches {
                let labelRange = match.range(at: 1)
                let targetRange = match.range(at: 2)
                guard targetRange.location != NSNotFound else { continue }
                let rawTarget = nsText.substring(with: targetRange)
                let label = labelRange.location != NSNotFound ? nsText.substring(with: labelRange) : nil
                record(rawTarget, label: label)
            }
        }

        // 2. Existing ChatFileLinks spans (code/text/image paths).
        for span in ChatFileLinks.scanSpans(in: text) {
            record(span.path)
        }

        // 3. Extended media/document/archive tokens (e.g. `report.pdf`, `/tmp/orders.xlsx`, `video.mp4`).
        if let regex = richTokenRegex {
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches {
                let token = nsText.substring(with: match.range)
                record(token)
            }
        }

        return results
    }

    private static let markdownLinkRegex = try? NSRegularExpression(
        pattern: #"!?\[([^\]]*)\]\(([^)\s]+(?:\s+[^)"]+)?)(?:\s+"[^"]*")?\)"#
    )

    private static let richTokenRegex = try? NSRegularExpression(
        pattern: #"(?:^|(?<=[\s(\[`"']))(\.?/?[A-Za-z0-9_.\-/]+\.[A-Za-z0-9]{2,6})(?=$|[\s)\]`,;:'"!?])"#
    )

    private static func normalizeLocalPath(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<"), s.hasSuffix(">"), s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !s.isEmpty, s.utf8.count <= 4096, !ChatFilePolicy.hasControlOrBidiChars(s) else { return nil }
        let lower = s.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("data:")
            || lower.hasPrefix("mailto:") || lower.hasPrefix("javascript:") || lower.hasPrefix("blob:")
            || s.hasPrefix("//") || s.hasPrefix("#") || s.hasPrefix("~") || s.contains("\\") {
            return nil
        }
        if lower.hasPrefix("file://") {
            let rest = s.dropFirst(7)
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            let host = rest[..<slash]
            if !host.isEmpty && host.lowercased() != "localhost" { return nil }
            s = String(rest[slash...])
        }
        if let hash = s.firstIndex(of: "#") { s = String(s[..<hash]) }
        if let query = s.firstIndex(of: "?") { s = String(s[..<query]) }
        if ChatFilePolicy.isWindowsDrivePath(s) { return nil }

        let isAbsolute = s.hasPrefix("/")
        var body = isAbsolute ? String(s.dropFirst()) : s
        while body.hasPrefix("./") { body = String(body.dropFirst(2)) }
        let segments = body.split(separator: "/").map(String.init)
        guard !segments.isEmpty else { return nil }
        for seg in segments {
            if seg == "." || seg == ".." || seg.hasPrefix(".") { return nil }
        }
        guard let base = segments.last,
              let dot = base.lastIndex(of: "."),
              dot != base.startIndex else { return nil }
        let ext = base[base.index(after: dot)...].lowercased()
        guard richExtensions.contains(ext) else { return nil }
        let normalized = (isAbsolute ? "/" : "") + segments.joined(separator: "/")
        if isAbsolute, ChatFilePolicy.isBlockedSystemPath(normalized) { return nil }
        if ChatFilePolicy.isSecretFilename(base) { return nil }
        return normalized
    }

    private static func displayTitle(label: String?, path: String) -> String {
        if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines),
           !label.isEmpty,
           !label.contains("/"),
           label.count <= 60 {
            return label
        }
        let name = path.split(separator: "/").last.map(String.init) ?? path
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            let stem = String(name[..<dot])
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
                .trimmingCharacters(in: .whitespaces)
            if !stem.isEmpty { return stem }
        }
        return name
    }
}

// MARK: - Subtitle formatting ("PDF, today", "Table, yesterday", "Video, Thursday")

public enum ChatFileSubtitleFormatting {
    public static func subtitle(
        for file: ChatFile,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let kindLabel = file.kind.displayLabel
        guard file.namedAt > 0 else { return kindLabel }
        let date = Date(timeIntervalSince1970: Double(file.namedAt) / 1000.0)
        return "\(kindLabel), \(relativeDay(for: date, now: now, calendar: calendar))"
    }

    public static func relativeDay(
        for date: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return "today"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday"
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: now),
           date >= weekAgo, date <= now {
            formatter.dateFormat = "EEEE"
            return formatter.string(from: date)
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        formatter.dateFormat = sameYear ? "MMM d" : "MMM d, yyyy"
        return formatter.string(from: date)
    }
}
