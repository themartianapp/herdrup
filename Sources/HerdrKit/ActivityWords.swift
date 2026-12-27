import Foundation

/// Input describing one tool step for plain-word activity summaries.
public struct ActivityStepInput: Sendable, Equatable {
    public let tool: String?
    public let status: String?
    public let error: String?
    public let intent: String?

    public init(tool: String? = nil, status: String? = nil, error: String? = nil, intent: String? = nil) {
        self.tool = tool
        self.status = status
        self.error = error
        self.intent = intent
    }

    public init(_ step: TranscriptStepRow) {
        self.tool = step.tool
        self.status = step.status.rawValue
        self.error = nil
        self.intent = step.intent
    }
}

/// Plain-word summary line for a finished work group, plus how many steps failed.
public struct ActivityWorkSummary: Sendable, Equatable {
    public let text: String
    public let failedCount: Int

    public init(text: String, failedCount: Int) {
        self.text = text
        self.failedCount = failedCount
    }
}

/// Plain-word summaries for agent work groups and running steps.
///
/// Kept byte-for-word identical to desktop's shared `activity-words.json` table:
/// raw tool names, file paths, shell commands and MCP prefixes are never exposed
/// in simple view.
public enum ActivityWords {
    public struct Group: Sendable, Equatable {
        public let id: String
        public let one: String
        public let many: String
        public let live: String
        public let tools: [String]
    }

    public static let maxParts = 3
    public static let moreLabel = "and more"
    public static let thinkingLabel = "Thought"
    public static let thinkingLiveLabel = "Thinking"
    public static let workingLiveLabel = "Working"
    public static let failedOne = "1 failed"
    public static let failedMany = "{n} failed"
    public static let mcpPrefixes: [String] = ["mcp__", "mcp_"]

    public static let shellCommandPrefixes: Set<String> = [
        "awk", "bash", "bun", "cargo", "cat", "cd", "chmod", "chown", "cmake",
        "cp", "curl", "docker", "env", "git", "grep", "jest",
        "kubectl", "ls", "mkdir", "mv", "node", "npm", "npx", "pnpm",
        "pytest", "python", "python3", "rg", "rm", "rsync", "rustc", "scp",
        "sed", "sh", "ssh", "sudo", "tar", "unzip", "vitest", "wget", "yarn",
        "zip", "zsh",
    ]

    public static let groups: [Group] = [
        Group(
            id: "read",
            one: "read a file",
            many: "read {n} files",
            live: "Reading a file",
            tools: [
                "read", "read_file", "view_file", "view_file_outline",
                "view_code_item", "notebookread", "notebook_read", "view_image",
            ]
        ),
        Group(
            id: "search_files",
            one: "searched files",
            many: "searched files {n} times",
            live: "Searching files",
            tools: [
                "grep", "grep_search", "grep_files", "ast_grep",
                "find", "find_by_name", "find_files", "glob",
                "ls", "list_dir", "lsp",
            ]
        ),
        Group(
            id: "search_web",
            one: "searched the web",
            many: "searched the web {n} times",
            live: "Searching the web",
            tools: ["web_search", "websearch", "search_web"]
        ),
        Group(
            id: "fetch_web",
            one: "checked a web page",
            many: "checked {n} web pages",
            live: "Checking a web page",
            tools: [
                "fetch", "webfetch", "web_fetch", "read_url_content",
                "view_content_chunk", "open_browser_url", "browser", "browser_subagent",
            ]
        ),
        Group(
            id: "edit",
            one: "changed a file",
            many: "changed {n} files",
            live: "Changing a file",
            tools: [
                "edit", "edit_file", "multiedit", "multi_edit", "ast_edit",
                "notebook", "notebookedit", "notebook_edit",
                "replace_file_content", "multi_replace_file_content", "apply_patch",
            ]
        ),
        Group(
            id: "write",
            one: "wrote a file",
            many: "wrote {n} files",
            live: "Writing a file",
            tools: ["write", "write_file", "write_to_file", "create_file"]
        ),
        Group(
            id: "command",
            one: "ran a command",
            many: "ran {n} commands",
            live: "Running a command",
            tools: [
                "bash", "bashoutput", "killshell", "shell", "shell_command",
                "exec_command", "local_shell", "container.exec", "run_command",
                "run_terminal_cmd", "command_status", "send_command_input",
                "write_stdin", "terminal", "python", "ssh", "manage_task",
            ]
        ),
        Group(
            id: "image",
            one: "made an image",
            many: "made {n} images",
            live: "Making an image",
            tools: ["generate_image", "image_generation", "render_mermaid"]
        ),
        Group(
            id: "subagent",
            one: "asked a helper",
            many: "asked {n} helpers",
            live: "Working with a helper",
            tools: [
                "task", "agent", "subagent", "taskoutput", "taskstop",
                "invoke_subagent", "define_subagent", "manage_subagents",
                "send_message", "spawn_agent", "send_input", "wait",
                "wait_agent", "close_agent", "run_workflow", "swarm",
            ]
        ),
        Group(
            id: "plan",
            one: "updated the plan",
            many: "updated the plan",
            live: "Updating the plan",
            tools: [
                "todo", "todo_write", "todowrite", "todoread",
                "update_plan", "update_steps", "task_boundary",
                "taskcreate", "taskupdate", "tasklist", "taskget",
            ]
        ),
        Group(
            id: "ask",
            one: "asked a question",
            many: "asked {n} questions",
            live: "Asking a question",
            tools: [
                "ask", "ask_user", "ask_question", "askuserquestion",
                "request_user_input", "notify_user",
            ]
        ),
        Group(
            id: "other",
            one: "used a tool",
            many: "used {n} tools",
            live: "Using a tool",
            tools: ["call_mcp_tool", "list_resources", "read_resource"]
        ),
    ]

    private static let otherGroup: Group = groups.first { $0.id == "other" } ?? Group(
        id: "other",
        one: "used a tool",
        many: "used {n} tools",
        live: "Using a tool",
        tools: []
    )

    private static let toolToGroup: [String: Group] = {
        var map: [String: Group] = [:]
        for group in groups {
            for name in group.tools {
                map[name.lowercased()] = group
            }
        }
        return map
    }()

    private static func classifyTool(_ rawTool: String?) -> Group {
        let normalized = (rawTool ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty { return otherGroup }
        if let direct = toolToGroup[normalized] { return direct }
        for prefix in mcpPrefixes where normalized.hasPrefix(prefix) {
            return otherGroup
        }
        return otherGroup
    }

    public static func isStepFailed(_ step: ActivityStepInput) -> Bool {
        let status = (step.status ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if status == "error" || status == "failed" { return true }
        if let error = step.error, !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }

    public static func isStepFailed(_ step: TranscriptStepRow) -> Bool {
        step.status == .error
    }

    private static func capitalizeFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return String(first).uppercased() + text.dropFirst()
    }

    /// Returns the agent's own plain-language intent sentence when it is safe to show,
    /// or `nil` if absent or if it looks like a raw command, file path, URL, or tool name.
    public static func plainLiveIntent(_ intent: String?, tool rawTool: String? = nil, detail: String? = nil) -> String? {
        let text = (intent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if text.contains("\r") || text.contains("\n") { return nil }
        if matchesStepDetail(text, detail: detail) { return nil }

        let lower = text.lowercased()
        let normalizedTool = (rawTool ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normalizedTool.isEmpty && lower == normalizedTool { return nil }
        if toolToGroup[lower] != nil { return nil }
        for prefix in mcpPrefixes where lower.hasPrefix(prefix) {
            return nil
        }

        if text.contains("://") || text.contains("\\") || containsShellSyntax(text) || containsCLIFlag(text) {
            return nil
        }

        let tokens = text.split(whereSeparator: \.isWhitespace)
        if tokens.count == 1 {
            if containsSingleTokenDisallowedPunctuation(text) || containsCamelCaseTransition(text) {
                return nil
            }
            if let firstChar = text.first, String(firstChar) != String(firstChar).uppercased() {
                return nil
            }
            return text
        }

        if let firstSub = tokens.first {
            let first = String(firstSub)
            if first == first.lowercased() && shellCommandPrefixes.contains(first) {
                return nil
            }
        }

        for rawTok in tokens {
            let tok = stripTokenWrapper(rawTok)
            if tok.isEmpty { continue }
            if isPathToken(tok) || isFileExtToken(tok) { return nil }
            if tok.contains("/") {
                let slashParts = tok.split(separator: "/", omittingEmptySubsequences: false).count
                if slashParts >= 3 || tok.contains(".") || tok.contains("_") {
                    return nil
                }
            }
        }
        return text
    }

    /// One quiet plain-word summary line for a finished work group.
    /// Never exposes raw tool names, paths, or commands; reports failed steps.
    public static func summarize(steps: [ActivityStepInput], hasThoughts: Bool = false) -> ActivityWorkSummary {
        if steps.isEmpty {
            return ActivityWorkSummary(text: hasThoughts ? thinkingLabel : "", failedCount: 0)
        }
        var counts: [String: Int] = [:]
        var failedCount = 0
        for step in steps {
            if isStepFailed(step) { failedCount += 1 }
            let group = classifyTool(step.tool)
            counts[group.id, default: 0] += 1
        }
        var phrases: [String] = []
        for group in groups {
            let n = counts[group.id] ?? 0
            if n <= 0 { continue }
            phrases.append(n == 1 ? group.one : group.many.replacingOccurrences(of: "{n}", with: String(n)))
        }
        let capped: [String]
        if phrases.count > maxParts {
            capped = Array(phrases.prefix(maxParts)) + [moreLabel]
        } else {
            capped = phrases
        }
        var text = capitalizeFirst(capped.joined(separator: ", "))
        if failedCount > 0 {
            let failedText = failedCount == 1
                ? failedOne
                : failedMany.replacingOccurrences(of: "{n}", with: String(failedCount))
            text = text.isEmpty ? capitalizeFirst(failedText) : "\(text) · \(failedText)"
        }
        return ActivityWorkSummary(text: text, failedCount: failedCount)
    }

    /// Convenience summary for a `TranscriptWork` group.
    public static func summarize(_ work: TranscriptWork) -> ActivityWorkSummary {
        summarize(steps: work.steps.map(ActivityStepInput.init), hasThoughts: !work.thoughts.isEmpty)
    }

    /// Plain-word label for an active/running step: prefers the agent's own sentence when safe,
    /// falling back to the shared table. Never exposes raw commands, paths, or tool names.
    public static func liveStepLabel(
        tool: String?,
        hasThoughts: Bool = false,
        intent: String? = nil,
        detail: String? = nil
    ) -> String {
        if let sentence = plainLiveIntent(intent, tool: tool, detail: detail) {
            return sentence
        }
        let normalized = (tool ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty {
            return hasThoughts ? thinkingLiveLabel : workingLiveLabel
        }
        return classifyTool(normalized).live
    }

    /// Plain-word live label for a running `TranscriptWork` group.
    /// Falls back to the page's working snapshot when no step is marked running, and
    /// reports any failed steps that already occurred in the group so failures stay visible.
    public static func liveLabel(for work: TranscriptWork, working: TranscriptWorking? = nil) -> String {
        let activeStep = work.steps.last { $0.status == .running }
        let hasThoughtsOnly = work.steps.isEmpty && !work.thoughts.isEmpty
        let base: String
        if let activeStep {
            base = liveStepLabel(
                tool: activeStep.tool,
                hasThoughts: false,
                intent: activeStep.intent,
                detail: activeStep.detail
            )
        } else {
            base = liveStepLabel(
                tool: working?.tool,
                hasThoughts: hasThoughtsOnly,
                intent: working?.intent
            )
        }
        let failedCount = work.steps.reduce(0) { $0 + (isStepFailed($1) ? 1 : 0) }
        guard failedCount > 0 else { return base }
        let failedText = failedCount == 1
            ? failedOne
            : failedMany.replacingOccurrences(of: "{n}", with: String(failedCount))
        return "\(base) · \(failedText)"
    }

    /// Whether the working footer at the tail of a chat would duplicate the final live work row.
    /// In simple view, always hide when the last row is already the live work row.
    /// In detailed view, hide when both display the same running step text.
    public static func shouldHideWorkingFooter(
        lastWork: TranscriptWork?,
        live: Bool,
        showDetails: Bool,
        workingIntent: String?,
        hasTrailingRows: Bool = false
    ) -> Bool {
        if hasTrailingRows || !live { return false }
        guard let lastWork, lastWork.live else { return false }
        if lastWork.steps.isEmpty && lastWork.thoughts.isEmpty { return false }
        if !showDetails { return true }
        guard let activeStep = lastWork.steps.last(where: { $0.status == .running }) else { return false }
        let stepIntent = activeStep.intent.trimmingCharacters(in: .whitespacesAndNewlines)
        let footerIntent = (workingIntent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return stepIntent == footerIntent
    }

    // MARK: - Plain-intent heuristics

    private static func normalizeForCommandMatch(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    private static func isCommandBoundary(_ scalar: UnicodeScalar?) -> Bool {
        guard let scalar else { return true }
        if scalar.properties.isWhitespace { return true }
        switch scalar {
        case "/", "-", "=", ":", ";":
            return true
        default:
            return false
        }
    }

    /// Rejects an intent that equals or starts the step's own command/detail (or the reverse).
    private static func matchesStepDetail(_ intent: String, detail: String?) -> Bool {
        let normDetail = normalizeForCommandMatch(detail ?? "")
        if normDetail.isEmpty { return false }
        let rawIntent = normalizeForCommandMatch(intent)
        if rawIntent.isEmpty { return false }
        let hadEllipsis: Bool
        let normIntent: String
        if rawIntent.hasSuffix("...") {
            hadEllipsis = true
            normIntent = String(rawIntent.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if rawIntent.hasSuffix("…") {
            hadEllipsis = true
            normIntent = String(rawIntent.dropLast(1)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            hadEllipsis = false
            normIntent = rawIntent
        }
        if normIntent.isEmpty { return false }
        if normIntent == normDetail { return true }
        if normDetail.hasPrefix(normIntent) {
            let nextScalar = normDetail.dropFirst(normIntent.count).unicodeScalars.first
            if hadEllipsis || isCommandBoundary(nextScalar) { return true }
        }
        if normIntent.hasPrefix(normDetail) {
            let nextScalar = normIntent.dropFirst(normDetail.count).unicodeScalars.first
            if isCommandBoundary(nextScalar) { return true }
        }
        return false
    }

    private static func containsShellSyntax(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar {
            case "|", "&", ";", "`", "$", ">", "<", "=":
                return true
            default:
                continue
            }
        }
        return false
    }

    /// Matches `(?:^|\s)--?[a-zA-Z0-9]`.
    private static func containsCLIFlag(_ text: String) -> Bool {
        let chars = Array(text.unicodeScalars)
        let count = chars.count
        var i = 0
        while i < count {
            let atBoundary = (i == 0) || chars[i - 1].properties.isWhitespace
            if atBoundary && chars[i] == "-" {
                var j = i + 1
                if j < count && chars[j] == "-" { j += 1 }
                if j < count && isASCIIAlnum(chars[j]) {
                    return true
                }
            }
            i += 1
        }
        return false
    }

    private static func containsSingleTokenDisallowedPunctuation(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar {
            case "_", ":", "/", ".", "-":
                return true
            default:
                continue
            }
        }
        return false
    }

    private static func containsCamelCaseTransition(_ text: String) -> Bool {
        var prevLower = false
        for scalar in text.unicodeScalars {
            let isUpper = scalar.value >= 65 && scalar.value <= 90
            let isLower = scalar.value >= 97 && scalar.value <= 122
            if prevLower && isUpper { return true }
            prevLower = isLower
        }
        return false
    }

    /// Strips leading `("' [` and trailing `)"'.,:;!?`.
    private static func stripTokenWrapper(_ raw: Substring) -> String {
        var start = raw.startIndex
        var end = raw.endIndex
        while start < end, isLeadingWrapper(raw[start]) {
            start = raw.index(after: start)
        }
        while end > start {
            let prev = raw.index(before: end)
            if isTrailingWrapper(raw[prev]) {
                end = prev
            } else {
                break
            }
        }
        return String(raw[start..<end])
    }

    private static func isLeadingWrapper(_ c: Character) -> Bool {
        c == "(" || c == "\"" || c == "'" || c == "["
    }

    private static func isTrailingWrapper(_ c: Character) -> Bool {
        c == ")" || c == "\"" || c == "'" || c == "." || c == "," || c == ":" || c == ";" || c == "!" || c == "?"
    }

    /// Matches `^(?:/|~/|\.\.?/|[a-zA-Z]:\\)`.
    private static func isPathToken(_ tok: String) -> Bool {
        if tok.hasPrefix("/") || tok.hasPrefix("~/") || tok.hasPrefix("./") || tok.hasPrefix("../") {
            return true
        }
        let scalars = Array(tok.unicodeScalars)
        if scalars.count >= 3 && isASCIILetter(scalars[0]) && scalars[1] == ":" && scalars[2] == "\\" {
            return true
        }
        return false
    }

    /// Matches `^[\w.~/@-]+\.[a-zA-Z0-9]{1,5}$`.
    private static func isFileExtToken(_ tok: String) -> Bool {
        guard let dotIndex = tok.lastIndex(of: ".") else { return false }
        let stem = tok[..<dotIndex]
        let ext = tok[tok.index(after: dotIndex)...]
        if stem.isEmpty || ext.isEmpty || ext.count > 5 { return false }
        for scalar in ext.unicodeScalars where !isASCIIAlnum(scalar) {
            return false
        }
        for scalar in stem.unicodeScalars {
            if !(isASCIIAlnum(scalar) || scalar == "_" || scalar == "." || scalar == "~"
                 || scalar == "/" || scalar == "@" || scalar == "-") {
                return false
            }
        }
        return true
    }

    private static func isASCIILetter(_ s: UnicodeScalar) -> Bool {
        (s.value >= 65 && s.value <= 90) || (s.value >= 97 && s.value <= 122)
    }

    private static func isASCIIAlnum(_ s: UnicodeScalar) -> Bool {
        isASCIILetter(s) || (s.value >= 48 && s.value <= 57)
    }
}
