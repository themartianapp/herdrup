import Foundation

// Wire types for `agent.transcript` and `agent.answer` (herdr#306–#308): an omp agent's
// conversation read from its own session file, paged by turn, for the Chat view.
//
// Decoding is deliberately forgiving below the entry level: a newer server may add entry
// kinds, statuses or note sources, and one unfamiliar value must not fail a whole page
// (the view would fall back to "unavailable" for a conversation it can mostly show).

// MARK: - Params

/// Params of `agent.transcript`. `before` and `after` are mutually exclusive (the server
/// refuses both); neither asks for the newest page. `subagent` pages that subagent's own
/// conversation (owner only) instead of the agent's; `review` pages a gitmoot review run's
/// conversation (owner only) the same way. `topic` pages that topic's conversation
/// instead (servers advertising `agent_topics` only). Nil values are left out of the request,
/// so a server that predates topics never sees the key.
public struct AgentTranscriptParams: Encodable, Sendable, Equatable {
    public let target: String
    public let before: String?
    public let after: String?
    public let limit: UInt32?
    public let subagent: String?
    /// A gitmoot run id (`TranscriptReview.runID`): pages that review's conversation.
    public let review: String?
    /// With `after`: the `before` cursor of the oldest page held, or "" when the whole
    /// session is held, so herdr re-sends changed origin marks for scrolled-in history too
    /// (herdr #430). Older servers ignore it.
    public let heldFrom: String?
    public let topic: String?
    /// `true` asks for `relay` entries (`transcript_relay_entries`); nil is not sent.
    public let relayEntries: Bool?
    /// Byte budget for a newest or `before` page (`transcript_max_bytes`); nil is not sent.
    public let maxBytes: UInt32?

    enum CodingKeys: String, CodingKey {
        case target, before, after, limit, subagent, review, topic
        case heldFrom = "held_from"
        case relayEntries = "relay_entries"
        case maxBytes = "max_bytes"
    }

    public init(target: String, before: String? = nil, after: String? = nil, limit: UInt32? = nil,
                subagent: String? = nil, review: String? = nil, heldFrom: String? = nil, topic: String? = nil,
                relayEntries: Bool? = nil, maxBytes: UInt32? = nil) {
        self.target = target
        self.before = before
        self.after = after
        self.limit = limit
        self.subagent = subagent
        self.review = review
        self.heldFrom = heldFrom
        self.topic = topic
        self.relayEntries = relayEntries
        self.maxBytes = maxBytes
    }
}

struct AgentAnswerParams: Encodable, Sendable {
    let target: String
    let askID: String
    let option: String

    enum CodingKeys: String, CodingKey {
        case target, option
        case askID = "ask_id"
    }
}

/// One field's answer for `agent.answer_form`. A field left out of `values` keeps omp's default.
public enum AskFormValue: Encodable, Sendable, Equatable {
    /// A choice field: the chosen option values (radio: exactly one), plus Other's text.
    case choice(options: [String], other: String? = nil)
    /// A text field.
    case text(String)

    enum CodingKeys: String, CodingKey { case options, other, text }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .choice(let options, let other):
            try c.encode(options, forKey: .options)
            try c.encodeIfPresent(other, forKey: .other)
        case .text(let text):
            try c.encode(text, forKey: .text)
        }
    }
}

struct AgentAnswerFormParams: Encodable, Sendable {
    let target: String
    let askID: String
    let values: [String: AskFormValue]

    enum CodingKeys: String, CodingKey {
        case target, values
        case askID = "ask_id"
    }
}

struct AgentDismissAskParams: Encodable, Sendable {
    let target: String
    let askID: String

    enum CodingKeys: String, CodingKey {
        case target
        case askID = "ask_id"
    }
}

// MARK: - Entries

/// How a guest prompt reached the agent.
public enum TranscriptAuthorVia: Sendable, Equatable {
    case herdrup
    case mcp
}

/// Who wrote a user turn. A guest prompt arrives as `author: "guest"` (with optional
/// `author_via: "mcp"` for AI apps) or, from older servers, as `author: "owner"` with a
/// `<label> (via MCP): <text>` prefix. Normalization happens once on decode.
public enum TranscriptAuthor: Sendable, Equatable {
    case owner
    case guest(name: String?, via: TranscriptAuthorVia = .herdrup)

    public var guestName: String? {
        if case .guest(let name, _) = self { return name }
        return nil
    }
}

/// Whose request a user turn was, as herdr records it (owner decision 2026-11-06). herdr marks a
/// brokered prompt that was not the owner's (gitmoot, a script, another agent) `origin: "other"`
/// and omits the field otherwise, so `mine` also covers "unknown": an older herdr, or a prompt
/// typed straight into the terminal. Independent of `TranscriptAuthor`, which names a guest.
public enum TranscriptOrigin: Sendable, Equatable {
    case mine
    case other
}

/// Which agent kinds can open in the Chat view given a server's advertised capabilities.
/// omp agents need `agent_transcript`; agy (Antigravity CLI), Claude Code (`claude`) and
/// Codex (`codex`) agents also need `transcript_agy`, `transcript_claude` and `transcript_codex`
/// respectively. Topics remain omp-only.
public enum AgentChatSupport {
    public static func isOmp(_ agentKind: String?) -> Bool {
        guard let kind = agentKind?.lowercased() else { return false }
        return kind == "omp" || kind.hasPrefix("omp ") || kind.hasPrefix("omp-")
    }

    public static func isAgy(_ agentKind: String?) -> Bool {
        guard let kind = agentKind?.lowercased() else { return false }
        return kind == "agy" || kind.hasPrefix("agy ") || kind.hasPrefix("agy-")
    }

    public static func isClaude(_ agentKind: String?) -> Bool {
        guard let kind = agentKind?.lowercased() else { return false }
        return kind == "claude" || kind.hasPrefix("claude ") || kind.hasPrefix("claude-")
    }

    public static func isCodex(_ agentKind: String?) -> Bool {
        guard let kind = agentKind?.lowercased() else { return false }
        return kind == "codex" || kind.hasPrefix("codex ") || kind.hasPrefix("codex-")
    }

    public static func maySupportChat(_ agentKind: String?) -> Bool {
        isOmp(agentKind) || isAgy(agentKind) || isClaude(agentKind) || isCodex(agentKind)
    }

    /// Gaps between transcript retries while Chat is temporarily refused (`transcript_unsupported`),
    /// in seconds. The last value repeats.
    public static let recoveryDelays: [UInt64] = [1, 2, 4, 8, 15, 30, 60]

    public static func supportsChat(
        _ agentKind: String?,
        transcriptCapable: Bool,
        agyCapable: Bool,
        claudeCapable: Bool = false,
        codexCapable: Bool = false
    ) -> Bool {
        guard transcriptCapable else { return false }
        if isOmp(agentKind) { return true }
        if isAgy(agentKind) { return agyCapable }
        if isClaude(agentKind) { return claudeCapable }
        if isCodex(agentKind) { return codexCapable }
        return false
    }

    /// Whether a pane should keep polling for transcript recovery at pane scope after a temporary
    /// `transcript_unsupported` refusal unmounted Chat (e.g. a fresh omp, agy, claude or codex
    /// agent whose session file or conversation DB opens late).
    public static func needsRecovery(
        _ agentKind: String?,
        transcriptCapable: Bool,
        agyCapable: Bool,
        claudeCapable: Bool = false,
        codexCapable: Bool = false,
        unsupported: Bool
    ) -> Bool {
        unsupported && supportsChat(
            agentKind,
            transcriptCapable: transcriptCapable,
            agyCapable: agyCapable,
            claudeCapable: claudeCapable,
            codexCapable: codexCapable
        )
    }
}

public extension ServerCapabilities {
    /// Whether this server serves `agent.transcript` for an agent of `agentKind`.
    func supportsChat(agentKind: String?) -> Bool {
        AgentChatSupport.supportsChat(
            agentKind,
            transcriptCapable: agentTranscript,
            agyCapable: transcriptAgy,
            claudeCapable: transcriptClaude,
            codexCapable: transcriptCodex
        )
    }
}

public enum TranscriptStepStatus: String, Sendable, Equatable {
    case running, ok, error
}

public enum TranscriptNoteSource: String, Sendable, Equatable {
    case gitmoot
    case asyncResult = "async_result"
    case advisor
    case other
}

public enum TranscriptTurnEndStatus: String, Sendable, Equatable {
    case done, error, aborted
}

/// One Gitmoot message an agent sent during a step (`step.messages_sent`).
public struct TranscriptSentMessage: Sendable, Equatable, Identifiable {
    public let id: String
    public let to: String
    public let replyTo: String?
    public let text: String?
    public let textTruncated: Bool

    public init(
        id: String,
        to: String,
        replyTo: String? = nil,
        text: String? = nil,
        textTruncated: Bool = false
    ) {
        self.id = id
        self.to = to
        self.replyTo = replyTo
        self.text = text
        self.textTruncated = textTruncated
    }

    enum CodingKeys: String, CodingKey {
        case id, to, text
        case replyTo = "reply_to"
        case textTruncated = "text_truncated"
    }

    static func decodeLossyArray(
        from container: KeyedDecodingContainer<TranscriptEntry.CodingKeys>,
        forKey key: TranscriptEntry.CodingKeys
    ) -> [TranscriptSentMessage] {
        guard var array = try? container.nestedUnkeyedContainer(forKey: key) else { return [] }
        var result: [TranscriptSentMessage] = []
        while !array.isAtEnd {
            guard let item = try? array.nestedContainer(keyedBy: CodingKeys.self) else {
                _ = try? array.decode(IgnoredJSONValue.self)
                continue
            }
            guard let id = decodeFlexibleID(from: item, forKey: .id), !id.isEmpty else {
                continue
            }
            let to = (try? item.decodeIfPresent(String.self, forKey: .to)) ?? ""
            let replyTo = decodeFlexibleID(from: item, forKey: .replyTo)
            let text = (try? item.decodeIfPresent(String.self, forKey: .text)) ?? nil
            let textTruncated = (try? item.decodeIfPresent(Bool.self, forKey: .textTruncated)) ?? false
            result.append(TranscriptSentMessage(
                id: id,
                to: to,
                replyTo: replyTo,
                text: text,
                textTruncated: textTruncated
            ))
        }
        return result
    }

    private static func decodeFlexibleID(
        from c: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> String? {
        if (try? c.decodeNil(forKey: key)) == true { return nil }
        if let s = try? c.decodeIfPresent(String.self, forKey: key) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let n = try? c.decodeIfPresent(UInt64.self, forKey: key) { return String(n) }
        if let n = try? c.decodeIfPresent(Int64.self, forKey: key) { return String(n) }
        return nil
    }
}

/// Discards any single malformed JSON element so an unkeyed container can advance past it.
private struct IgnoredJSONValue: Decodable {
    init(from decoder: Decoder) throws {
        if var array = try? decoder.unkeyedContainer() {
            while !array.isAtEnd { _ = try? array.decode(IgnoredJSONValue.self) }
        } else if let dict = try? decoder.container(keyedBy: AnyKey.self) {
            for key in dict.allKeys { _ = try? dict.decode(IgnoredJSONValue.self, forKey: key) }
        } else if let single = try? decoder.singleValueContainer() {
            _ = single.decodeNil()
        }
    }

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
    }
}

public struct TranscriptStep: Sendable, Equatable {
    public let tool: String
    public let intent: String
    public let status: TranscriptStepStatus
    /// Owner only; at most 300 characters.
    public let detail: String?
    /// Gitmoot messages sent during this step (`messages_sent`).
    public let messagesSent: [TranscriptSentMessage]

    public init(
        tool: String,
        intent: String,
        status: TranscriptStepStatus,
        detail: String? = nil,
        messagesSent: [TranscriptSentMessage] = []
    ) {
        self.tool = tool
        self.intent = intent
        self.status = status
        self.detail = detail
        self.messagesSent = messagesSent
    }
}

public struct TranscriptNote: Sendable, Equatable {
    public let source: TranscriptNoteSource
    public let title: String
    public let from: String?
    public let body: String
    /// Referenced Gitmoot message IDs (`message_ids`, jerryfane/herdr #943).
    /// Empty when absent on older servers or non-Gitmoot notes.
    public let messageIDs: [String]
    /// How each background job of an `async_result` note ended, in its order: `completed`,
    /// `failed` or `cancelled` (`job_statuses`, jerryfane/herdr #1248). Empty on older servers
    /// and when omp did not say.
    public let jobStatuses: [String]

    public init(
        source: TranscriptNoteSource,
        title: String,
        from: String? = nil,
        body: String,
        messageIDs: [String] = [],
        jobStatuses: [String] = []
    ) {
        self.source = source
        self.title = title
        self.from = from
        self.body = body
        self.messageIDs = messageIDs
        self.jobStatuses = jobStatuses
    }
}

public struct TranscriptModel: Decodable, Sendable, Equatable {
    public let provider: String
    public let id: String
    /// The agent harness running this session (`"omp"`, `"agy"`, etc.).
    public let harness: String?
    /// The thinking (effort) level: minimal, low, medium, high, xhigh or max. Absent when
    /// thinking is off, or while `auto` has not picked a level yet.
    public let thinkingLevel: String?
    /// The level is omp's `auto`: `thinkingLevel` is what auto resolved to, if anything.
    public let thinkingAuto: Bool

    public init(provider: String, id: String, harness: String? = nil, thinkingLevel: String? = nil, thinkingAuto: Bool = false) {
        self.provider = provider
        self.id = id
        self.harness = harness
        self.thinkingLevel = thinkingLevel
        self.thinkingAuto = thinkingAuto
    }

    enum CodingKeys: String, CodingKey {
        case provider, id, harness
        case thinkingLevel = "thinking_level"
        case thinkingAuto = "thinking_auto"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(provider: try c.decode(String.self, forKey: .provider),
                  id: try c.decode(String.self, forKey: .id),
                  harness: try c.decodeIfPresent(String.self, forKey: .harness),
                  thinkingLevel: try c.decodeIfPresent(String.self, forKey: .thinkingLevel),
                  thinkingAuto: try c.decodeIfPresent(Bool.self, forKey: .thinkingAuto) ?? false)
    }

    /// Normalized harness prefix (`"omp"`, `"agy"`, etc.), preferring the wire field and
    /// falling back to the pane's agent kind when talking to an older herdr.
    private func resolvedHarness(fallback: String?) -> String? {
        let raw = (harness ?? fallback)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw, !raw.isEmpty else { return nil }
        return raw.lowercased()
    }

    /// The effort as the chat words it: "high", "high (auto)" once auto picked a level,
    /// "auto" before it has; nil without a level.
    public var effort: String? {
        switch (thinkingLevel, thinkingAuto) {
        case (let level?, false): return level
        case (let level?, true): return "\(level) (auto)"
        case (nil, true): return "auto"
        case (nil, false): return nil
        }
    }

    /// The chat's model line: "omp · claude-opus-5-5 · high", or without harness/effort when absent.
    public func label(harness fallback: String? = nil) -> String {
        [resolvedHarness(fallback: fallback), id, effort]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// "Model: omp, anthropic, claude-opus-5-5, effort high".
    public func accessibilityLabel(harness fallback: String? = nil) -> String {
        let prefix = resolvedHarness(fallback: fallback).map { "\($0), " } ?? ""
        return "Model: \(prefix)\(provider), \(id)" + (effort.map { ", effort \($0)" } ?? "")
    }
}

public struct TranscriptRecap: Decodable, Sendable, Equatable {
    public let turnID: String
    public let text: String
    enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case text
    }
}

public enum TranscriptTaskStatus: String, Sendable, Equatable {
    case pending, completed, blocked, unknown
    case inProgress = "in_progress"
}

public struct TranscriptPlanItem: Decodable, Sendable, Equatable {
    public let text: String
    public let done: Bool
    public let status: TranscriptTaskStatus
    public let phase: String?
    public let blocker: String?

    public init(text: String, done: Bool, status: TranscriptTaskStatus? = nil,
                phase: String? = nil, blocker: String? = nil) {
        self.text = text
        self.status = status ?? (done ? .completed : .unknown)
        self.done = self.status == .completed
        self.phase = phase
        self.blocker = blocker
    }

    enum CodingKeys: String, CodingKey { case text, done, status, phase, blocker }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decodeIfPresent(String.self, forKey: .status).flatMap(TranscriptTaskStatus.init(rawValue:))
        self.init(text: try c.decode(String.self, forKey: .text),
                  done: try c.decodeIfPresent(Bool.self, forKey: .done) ?? false,
                  status: status,
                  phase: try c.decodeIfPresent(String.self, forKey: .phase),
                  blocker: try c.decodeIfPresent(String.self, forKey: .blocker))
    }
}

public struct TranscriptQuestion: Decodable, Sendable, Equatable {
    public let question: String
    public let options: [String]
    public let multi: Bool
    /// Index into `options` omp marked as its recommendation.
    public let recommended: Int?

    public init(question: String, options: [String], multi: Bool = false, recommended: Int? = nil) {
        self.question = question
        self.options = options
        self.multi = multi
        self.recommended = recommended
    }

    enum CodingKeys: String, CodingKey { case question, options, multi, recommended }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = try c.decode(String.self, forKey: .question)
        options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
        multi = try c.decodeIfPresent(Bool.self, forKey: .multi) ?? false
        recommended = try c.decodeIfPresent(Int.self, forKey: .recommended)
    }
}

/// omp's `ask` (≥ 18.18.3) is one HTML form; herdr parses it into this (the contract's
/// `form`). Each field is one step of the chat's stepper.
public struct AskForm: Decodable, Sendable, Equatable {
    /// Plain text of the context before the first section or field; paragraphs split by "\n\n".
    public let intro: String?
    /// The same context as Markdown (tables, bold, lists); nil from servers that predate
    /// `intro_markdown` and send only `intro`.
    public let introMarkdown: String?
    public let fields: [AskFormField]

    public init(intro: String? = nil, introMarkdown: String? = nil, fields: [AskFormField]) {
        self.intro = intro
        self.introMarkdown = introMarkdown
        self.fields = fields
    }

    enum CodingKeys: String, CodingKey {
        case intro, fields
        case introMarkdown = "intro_markdown"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        intro = try c.decodeIfPresent(String.self, forKey: .intro)
        introMarkdown = try c.decodeIfPresent(String.self, forKey: .introMarkdown)
        fields = try c.decodeIfPresent([AskFormField].self, forKey: .fields) ?? []
    }

    /// Every field the app knows how to fill: a form with any other kind is shown read-only.
    public var isFillable: Bool { !fields.isEmpty && fields.allSatisfy { $0.kind != .unknown } }
}

public enum AskFormFieldKind: String, Sendable, Equatable {
    case choice, text
    /// A kind this app does not know (a newer server).
    case unknown
}

public struct AskFormOption: Decodable, Sendable, Equatable {
    /// What `agent.answer_form` sends back.
    public let value: String
    public let label: String
    /// omp's recommendation and the default.
    public let checked: Bool
    public let disabled: Bool

    public init(value: String, label: String, checked: Bool = false, disabled: Bool = false) {
        self.value = value
        self.label = label
        self.checked = checked
        self.disabled = disabled
    }

    enum CodingKeys: String, CodingKey { case value, label, checked, disabled }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value = try c.decode(String.self, forKey: .value)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? value
        checked = try c.decodeIfPresent(Bool.self, forKey: .checked) ?? false
        disabled = try c.decodeIfPresent(Bool.self, forKey: .disabled) ?? false
    }
}

public struct AskFormField: Decodable, Sendable, Equatable, Identifiable {
    public let name: String
    public let kind: AskFormFieldKind
    /// The section's `<legend>` when the field is alone in it (or has no label of its own),
    /// else the field's own label, else nil.
    public let title: String?
    /// Plain text of the context in this field's section before it.
    public let description: String?
    /// The same context as Markdown; nil from servers that send only `description`.
    public let descriptionMarkdown: String?
    /// A checkbox group or `<select multiple>`.
    public let multi: Bool
    /// Drawn from a `<select>`: no Other.
    public let select: Bool
    /// omp adds "Other: type your own" to this field.
    public let other: Bool
    public let required: Bool
    public let options: [AskFormOption]
    /// Text fields only.
    public let inputType: String?
    public let placeholder: String?
    public let value: String?
    /// Text fields: numeric `min` / `max` (herdr sends numbers only).
    public let min: Double?
    public let max: Double?
    public let minLength: Int?
    public let maxLength: Int?
    public let pattern: String?

    public var id: String { name }

    public init(name: String, kind: AskFormFieldKind, title: String? = nil, description: String? = nil,
                descriptionMarkdown: String? = nil,
                multi: Bool = false, select: Bool = false, other: Bool = false, required: Bool = false,
                options: [AskFormOption] = [], inputType: String? = nil, placeholder: String? = nil,
                value: String? = nil, min: Double? = nil, max: Double? = nil, minLength: Int? = nil,
                maxLength: Int? = nil, pattern: String? = nil) {
        self.name = name
        self.kind = kind
        self.title = title
        self.description = description
        self.descriptionMarkdown = descriptionMarkdown
        self.multi = multi
        self.select = select
        self.other = other
        self.required = required
        self.options = options
        self.inputType = inputType
        self.placeholder = placeholder
        self.value = value
        self.min = min
        self.max = max
        self.minLength = minLength
        self.maxLength = maxLength
        self.pattern = pattern
    }

    enum CodingKeys: String, CodingKey {
        case name, kind, title, description, multi, select, other, required, options, placeholder, value
        case min, max, pattern
        case inputType = "input_type"
        case descriptionMarkdown = "description_markdown"
        case minLength = "minlength"
        case maxLength = "maxlength"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            name: try c.decode(String.self, forKey: .name),
            kind: (try c.decodeIfPresent(String.self, forKey: .kind)).flatMap(AskFormFieldKind.init(rawValue:))
                ?? .unknown,
            title: try c.decodeIfPresent(String.self, forKey: .title),
            description: try c.decodeIfPresent(String.self, forKey: .description),
            descriptionMarkdown: try c.decodeIfPresent(String.self, forKey: .descriptionMarkdown),
            multi: try c.decodeIfPresent(Bool.self, forKey: .multi) ?? false,
            select: try c.decodeIfPresent(Bool.self, forKey: .select) ?? false,
            other: try c.decodeIfPresent(Bool.self, forKey: .other) ?? false,
            required: try c.decodeIfPresent(Bool.self, forKey: .required) ?? false,
            options: try c.decodeIfPresent([AskFormOption].self, forKey: .options) ?? [],
            inputType: try c.decodeIfPresent(String.self, forKey: .inputType),
            placeholder: try c.decodeIfPresent(String.self, forKey: .placeholder),
            value: try c.decodeIfPresent(String.self, forKey: .value),
            // Constraints the app does not enforce (herdr validates): one it cannot read
            // must not cost the form.
            min: (try? c.decodeIfPresent(Double.self, forKey: .min)) ?? nil,
            max: (try? c.decodeIfPresent(Double.self, forKey: .max)) ?? nil,
            minLength: (try? c.decodeIfPresent(Int.self, forKey: .minLength)) ?? nil,
            maxLength: (try? c.decodeIfPresent(Int.self, forKey: .maxLength)) ?? nil,
            pattern: try c.decodeIfPresent(String.self, forKey: .pattern))
    }

    /// The options omp preselected (its recommendation).
    public var defaultValues: [String] { options.filter(\.checked).map(\.value) }
}

/// One answered field, from omp's `details.answers` (`form_answer`).
public struct AskFormAnswer: Codable, Sendable, Equatable {
    public let name: String
    public let question: String
    /// The option label, `Other: <text>`, or comma-joined labels.
    public let answer: String

    public init(name: String, question: String, answer: String) {
        self.name = name
        self.question = question
        self.answer = answer
    }
}

/// How a form ask ended (`form_status`).
public enum AskFormStatus: String, Sendable, Equatable {
    case answered
    case timedOut = "timed_out"
    case cancelled
}

public struct TranscriptAsk: Sendable, Equatable {
    public let questions: [TranscriptQuestion]
    /// The options picked (`selectedOptions`); nil while unanswered. For a form: one
    /// "<title>: <answer>" line per field.
    public let answer: [String]?
    /// omp's HTML form; nil for an older `questions[]` ask.
    public let form: AskForm?
    /// The form's answers once omp recorded them.
    public let formAnswer: [AskFormAnswer]?
    public let formStatus: AskFormStatus?
    /// Local only, never on the wire: this device sent these answers and herdr could not
    /// confirm them yet (`sent_unconfirmed`). omp's own `form_answer` replaces them.
    public let sentFormAnswer: [AskFormAnswer]?

    public init(questions: [TranscriptQuestion], answer: [String]? = nil, form: AskForm? = nil,
                formAnswer: [AskFormAnswer]? = nil, formStatus: AskFormStatus? = nil,
                sentFormAnswer: [AskFormAnswer]? = nil) {
        self.questions = questions
        self.answer = answer
        self.form = form
        self.formAnswer = formAnswer
        self.formStatus = formStatus
        self.sentFormAnswer = sentFormAnswer
    }

    /// Answered, timed out or cancelled: nothing is waiting on it any more.
    public var isSettled: Bool { answer != nil || formStatus != nil }
}

/// Where a topic suggestion stands (`TopicSuggestionState`).
public enum TopicSuggestionState: String, Sendable, Equatable {
    case open
    /// A topic was started from it (`topicID`).
    case accepted
    case dismissed
    /// A state this app does not know yet: drawn as nothing.
    case unknown
}

/// A `topic_suggestion` entry: the agent suggests a topic and picked the messages that come
/// along. The user never selects them; the chat only says how many.
public struct TranscriptTopicSuggestion: Sendable, Equatable {
    public let title: String
    /// Why the agent suggests it, in its words.
    public let reason: String
    /// The Inbox entries the topic starts with.
    public let messageIDs: [String]
    /// How many messages come along (`message_count`, else the ids').
    public let messageCount: Int
    public let state: TopicSuggestionState
    /// The topic started from it, once accepted.
    public let topicID: String?
    /// Who accepted or dismissed it: `owner`, or a guest's name.
    public let by: String?

    public init(title: String, reason: String = "", messageIDs: [String] = [], messageCount: Int? = nil,
                state: TopicSuggestionState, topicID: String? = nil, by: String? = nil) {
        self.title = title
        self.reason = reason
        self.messageIDs = messageIDs
        self.messageCount = messageCount ?? messageIDs.count
        self.state = state
        self.topicID = topicID
        self.by = by
    }
}

/// Which way a `relay` went between the Inbox and a topic.
public enum TranscriptRelayDirection: String, Sendable, Equatable {
    /// The Inbox sent it into this topic (`from` is "Inbox").
    case toTopic = "to_topic"
    /// A topic sent it to the Inbox (`from` is the topic's title).
    case toInbox = "to_inbox"
    case unknown
}

/// A `relay` entry: a message the Inbox handed to a topic, or a topic to the Inbox. omp writes
/// it as a user turn with a wrapper; herdr strips the wrapper and says who sent it. An older
/// herdr sends the same entry as `user`.
public struct TranscriptRelay: Sendable, Equatable {
    /// "Inbox", or the sending topic's title.
    public let from: String
    /// The sending topic's id; nil when the Inbox sent it.
    public let topicID: String?
    public let direction: TranscriptRelayDirection
    /// The message, markdown.
    public let text: String

    public init(from: String, topicID: String? = nil, direction: TranscriptRelayDirection, text: String) {
        self.from = from
        self.topicID = topicID
        self.direction = direction
        self.text = text
    }

    /// "From Inbox", "From topic Trip": who handed the message over. A sending topic
    /// (`topic_id`) is named as one, whichever page shows it.
    public var label: String {
        let fromTopic = !(topicID ?? "").isEmpty
        let name = from.isEmpty ? (fromTopic ? "a topic" : "Inbox") : from
        return fromTopic ? "From topic \(name)" : "From \(name)"
    }
}

public struct TranscriptEntry: Decodable, Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case user(text: String, author: TranscriptAuthor, origin: TranscriptOrigin = .mine)
        /// Markdown. `final` marks the turn's final answer; a non-final reply is text omp
        /// wrote before a tool call, a real mid-task update.
        case reply(text: String, final: Bool)
        case thinking(text: String)
        case step(TranscriptStep)
        case note(TranscriptNote)
        case plan([TranscriptPlanItem])
        case ask(TranscriptAsk)
        case turnEnd(status: TranscriptTurnEndStatus, error: String?)
        case summary(text: String, tokensBefore: UInt64? = nil, tokensAfter: UInt64? = nil)
        /// The agent suggests starting a topic with messages it picked (`topic_suggestion`). Its
        /// newest state wins: an `after` page re-sends it under the same id when it changes.
        case topicSuggestion(TranscriptTopicSuggestion)
        /// A message the Inbox handed to a topic, or a topic to the Inbox (`relay`).
        case relay(TranscriptRelay)
        /// A kind this app does not know; ignored by the view (contract: clients MUST
        /// ignore unknown kinds).
        case unknown(String)
    }

    public let id: String
    public let tsMs: UInt64
    public let kind: Kind

    public init(id: String, tsMs: UInt64, kind: Kind) {
        self.id = id
        self.tsMs = tsMs
        self.kind = kind
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, text, author, final, tool, intent, status, detail, source, title, from, body
        case items, questions, answer, error, origin, form, reason, state, by, direction
        case tsMs = "ts_ms"
        case authorName = "author_name"
        case authorVia = "author_via"
        case formAnswer = "form_answer"
        case formStatus = "form_status"
        case messageIDs = "message_ids"
        case messagesSent = "messages_sent"
        case jobStatuses = "job_statuses"
        case messageCount = "message_count"
        case topicID = "topic_id"
        case tokensBefore = "tokens_before"
        case tokensAfter = "tokens_after"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        tsMs = try c.decodeIfPresent(UInt64.self, forKey: .tsMs) ?? 0
        let kindName = try c.decode(String.self, forKey: .kind)
        func text() throws -> String { try c.decodeIfPresent(String.self, forKey: .text) ?? "" }
        switch kindName {
        case "user":
            let rawAuthor = try c.decodeIfPresent(String.self, forKey: .author)
            let authorName = try c.decodeIfPresent(String.self, forKey: .authorName)
            let authorVia = (try? c.decodeIfPresent(String.self, forKey: .authorVia)) ?? nil
            let normalized = GuestPromptAttribution.normalize(
                rawAuthor: rawAuthor,
                authorName: authorName,
                authorVia: authorVia,
                text: try text()
            )
            // Only "other" is a claim; anything else (absent, unknown) stays the owner's, so
            // the up arrow never loses a turn to data it cannot read.
            let origin: TranscriptOrigin = try c.decodeIfPresent(String.self, forKey: .origin) == "other"
                ? .other : .mine
            kind = .user(text: normalized.text, author: normalized.author, origin: origin)
        case "reply":
            kind = .reply(text: try text(), final: try c.decodeIfPresent(Bool.self, forKey: .final) ?? false)
        case "thinking":
            kind = .thinking(text: try text())
        case "step":
            let tool = try c.decodeIfPresent(String.self, forKey: .tool) ?? ""
            let intent = try c.decodeIfPresent(String.self, forKey: .intent) ?? tool
            // An unfamiliar status is treated as finished: a step that never stops
            // "running" would keep a blue dot on forever.
            let status = (try c.decodeIfPresent(String.self, forKey: .status))
                .flatMap(TranscriptStepStatus.init(rawValue:)) ?? .ok
            let messagesSent = TranscriptSentMessage.decodeLossyArray(from: c, forKey: .messagesSent)
            kind = .step(TranscriptStep(tool: tool, intent: intent, status: status,
                                        detail: try c.decodeIfPresent(String.self, forKey: .detail),
                                        messagesSent: messagesSent))
        case "note":
            let source = (try c.decodeIfPresent(String.self, forKey: .source))
                .flatMap(TranscriptNoteSource.init(rawValue:)) ?? .other
            let rawIDs: [String]
            if let stringIDs = try? c.decode([String].self, forKey: .messageIDs) {
                rawIDs = stringIDs
            } else if let intIDs = try? c.decode([UInt64].self, forKey: .messageIDs) {
                rawIDs = intIDs.map(String.init)
            } else {
                rawIDs = []
            }
            kind = .note(TranscriptNote(
                source: source,
                title: try c.decodeIfPresent(String.self, forKey: .title) ?? "",
                from: try c.decodeIfPresent(String.self, forKey: .from),
                body: try c.decodeIfPresent(String.self, forKey: .body) ?? "",
                messageIDs: rawIDs,
                jobStatuses: (try? c.decode([String].self, forKey: .jobStatuses)) ?? []))
        case "plan":
            kind = .plan(try c.decodeIfPresent([TranscriptPlanItem].self, forKey: .items) ?? [])
        case "ask":
            // A form this app cannot read falls back to the `questions` herdr keeps for
            // older apps, rather than failing the page.
            kind = .ask(TranscriptAsk(
                questions: try c.decodeIfPresent([TranscriptQuestion].self, forKey: .questions) ?? [],
                answer: try c.decodeIfPresent([String].self, forKey: .answer),
                form: (try? c.decodeIfPresent(AskForm.self, forKey: .form)) ?? nil,
                formAnswer: (try? c.decodeIfPresent([AskFormAnswer].self, forKey: .formAnswer)) ?? nil,
                formStatus: (try c.decodeIfPresent(String.self, forKey: .formStatus))
                    .flatMap(AskFormStatus.init(rawValue:))))
        case "turn_end":
            let status = (try c.decodeIfPresent(String.self, forKey: .status))
                .flatMap(TranscriptTurnEndStatus.init(rawValue:)) ?? .done
            kind = .turnEnd(status: status, error: try c.decodeIfPresent(String.self, forKey: .error))
        case "summary":
            kind = .summary(
                text: try text(),
                tokensBefore: try c.decodeIfPresent(UInt64.self, forKey: .tokensBefore),
                tokensAfter: try c.decodeIfPresent(UInt64.self, forKey: .tokensAfter)
            )
        case "topic_suggestion":
            let ids = (try? c.decodeIfPresent([String].self, forKey: .messageIDs)) ?? nil
            let count = (try? c.decodeIfPresent(UInt64.self, forKey: .messageCount)) ?? nil
            kind = .topicSuggestion(TranscriptTopicSuggestion(
                title: (try? c.decodeIfPresent(String.self, forKey: .title)) ?? "",
                reason: (try? c.decodeIfPresent(String.self, forKey: .reason)) ?? "",
                messageIDs: ids ?? [],
                messageCount: count.map(Int.init) ?? ids?.count ?? 0,
                state: ((try? c.decodeIfPresent(String.self, forKey: .state)) ?? nil)
                    .flatMap(TopicSuggestionState.init(rawValue:)) ?? .unknown,
                topicID: (try? c.decodeIfPresent(String.self, forKey: .topicID)) ?? nil,
                by: (try? c.decodeIfPresent(String.self, forKey: .by)) ?? nil))
        case "relay":
            kind = .relay(TranscriptRelay(
                from: (try? c.decodeIfPresent(String.self, forKey: .from)) ?? "",
                topicID: (try? c.decodeIfPresent(String.self, forKey: .topicID)) ?? nil,
                direction: ((try? c.decodeIfPresent(String.self, forKey: .direction)) ?? nil)
                    .flatMap(TranscriptRelayDirection.init(rawValue:)) ?? .unknown,
                text: try text()))
        default:
            kind = .unknown(kindName)
        }
    }
}

/// The newest ask with no answer yet (`pending_ask`).
public struct TranscriptPendingAsk: Decodable, Sendable, Equatable {
    public let id: String
    public let questions: [TranscriptQuestion]
    /// Single question, single-select, at least one option, and this caller may answer
    /// (false for guests of a host older than guest answers): only then can the chat's
    /// buttons answer it. Always false for a form (`formAnswerable` instead).
    public let answerable: Bool
    /// omp's HTML form; nil for an older `questions[]` ask.
    public let form: AskForm?
    /// herdr can drive this form's terminal dialog for this caller (`agent.answer_form`).
    public let formAnswerable: Bool
    /// herdr can dismiss this ask for this caller (`agent.dismiss_ask`, Esc in omp's dialog),
    /// owner or guest. False on servers without it: the chat offers no Dismiss.
    public let dismissable: Bool

    /// Whether the chat's buttons could answer this question's shape: one single-select
    /// question with options, exactly the server's rule for `answerable`.
    public var hasAnswerableShape: Bool {
        guard form == nil, questions.count == 1, let only = questions.first else { return false }
        return !only.multi && !only.options.isEmpty
    }

    /// The question's shape is answerable but the server says this caller may not answer
    /// it: a host that keeps answers for the owner.
    public var isWithheldFromCaller: Bool { hasAnswerableShape && !answerable }

    public init(id: String, questions: [TranscriptQuestion], answerable: Bool, form: AskForm? = nil,
                formAnswerable: Bool = false, dismissable: Bool = false) {
        self.id = id
        self.questions = questions
        self.answerable = answerable
        self.form = form
        self.formAnswerable = formAnswerable
        self.dismissable = dismissable
    }

    enum CodingKeys: String, CodingKey {
        case id, questions, answerable, form, dismissable
        case formAnswerable = "form_answerable"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        questions = try c.decodeIfPresent([TranscriptQuestion].self, forKey: .questions) ?? []
        answerable = try c.decodeIfPresent(Bool.self, forKey: .answerable) ?? false
        form = (try? c.decodeIfPresent(AskForm.self, forKey: .form)) ?? nil
        formAnswerable = try c.decodeIfPresent(Bool.self, forKey: .formAnswerable) ?? false
        dismissable = try c.decodeIfPresent(Bool.self, forKey: .dismissable) ?? false
    }
}

/// What omp is doing right now, from its newest running step.
public struct TranscriptWorking: Decodable, Sendable, Equatable {
    public let intent: String
    public let tool: String
    public let sinceMs: UInt64

    public init(intent: String, tool: String, sinceMs: UInt64) {
        self.intent = intent
        self.tool = tool
        self.sinceMs = sinceMs
    }

    enum CodingKeys: String, CodingKey {
        case intent, tool
        case sinceMs = "since_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tool = try c.decodeIfPresent(String.self, forKey: .tool) ?? ""
        intent = try c.decodeIfPresent(String.self, forKey: .intent) ?? tool
        sinceMs = try c.decodeIfPresent(UInt64.self, forKey: .sinceMs) ?? 0
    }
}

/// The agent is compacting its context (`compacting` on `agent.transcript`).
public struct TranscriptCompacting: Decodable, Sendable, Equatable {
    public let sinceMs: UInt64
    public let reason: String?
    public let manual: Bool

    public init(sinceMs: UInt64, reason: String? = nil, manual: Bool = false) {
        self.sinceMs = sinceMs
        self.reason = reason
        self.manual = manual
    }

    enum CodingKeys: String, CodingKey {
        case reason, manual
        case sinceMs = "since_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sinceMs = try c.decodeIfPresent(UInt64.self, forKey: .sinceMs) ?? 0
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        manual = try c.decodeIfPresent(Bool.self, forKey: .manual) ?? false
    }
}

/// Human-readable token count formatting for compaction summaries (e.g. `163k → 35k`).
public enum TranscriptTokens {
    public static func format(_ count: UInt64) -> String {
        if count < 1_000 { return "\(count)" }
        if count < 999_500 {
            let thousands = (count + 500) / 1_000
            return "\(thousands)k"
        }
        let tenthsOfMillion = (count + 50_000) / 100_000
        let whole = tenthsOfMillion / 10
        let frac = tenthsOfMillion % 10
        return frac == 0 ? "\(whole)M" : "\(whole).\(frac)M"
    }

    public static func summaryLabel(text: String, tokensBefore: UInt64?, tokensAfter: UInt64?) -> String {
        if let before = tokensBefore, let after = tokensAfter {
            return "Context compacted · \(format(before)) → \(format(after))"
        }
        if let before = tokensBefore {
            return "Context compacted · \(format(before))"
        }
        return text
    }
}

public enum TranscriptSubagentStatus: String, Sendable, Equatable {
    case running, completed, failed, aborted, unknown

    public var isRunning: Bool { self == .running }
}

/// A subagent the agent spawned with omp's `task` tool, as the page's live metadata: every
/// one still running, plus those that finished since the newest prompt.
public struct TranscriptSubagent: Decodable, Sendable, Equatable, Identifiable {
    /// omp's agent (job) id, e.g. `AppHeadReview`.
    public let id: String
    /// The agent type, e.g. `reviewer`; may be empty.
    public let agent: String
    /// omp's progress description, else the spawn's name.
    public let label: String?
    /// The start of the assignment (owner only).
    public let task: String?
    public let status: TranscriptSubagentStatus
    public let startedMs: UInt64
    public let finishedMs: UInt64?
    public let durationMs: UInt64?
    /// The intent of the subagent's newest tool call, and when it started.
    public let lastIntent: String?
    public let lastMs: UInt64?
    /// The subagent's own conversation can be paged (`agent.transcript` with `subagent`).
    public let hasTranscript: Bool

    public init(id: String, agent: String = "", label: String? = nil, task: String? = nil,
                status: TranscriptSubagentStatus, startedMs: UInt64, finishedMs: UInt64? = nil,
                durationMs: UInt64? = nil, lastIntent: String? = nil, lastMs: UInt64? = nil,
                hasTranscript: Bool = false) {
        self.id = id
        self.agent = agent
        self.label = label
        self.task = task
        self.status = status
        self.startedMs = startedMs
        self.finishedMs = finishedMs
        self.durationMs = durationMs
        self.lastIntent = lastIntent
        self.lastMs = lastMs
        self.hasTranscript = hasTranscript
    }

    enum CodingKeys: String, CodingKey {
        case id, agent, label, task, status
        case startedMs = "started_ms"
        case finishedMs = "finished_ms"
        case durationMs = "duration_ms"
        case lastIntent = "last_intent"
        case lastMs = "last_ms"
        case hasTranscript = "has_transcript"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id),
                  agent: try c.decodeIfPresent(String.self, forKey: .agent) ?? "",
                  label: try c.decodeIfPresent(String.self, forKey: .label),
                  task: try c.decodeIfPresent(String.self, forKey: .task),
                  status: try c.decodeIfPresent(String.self, forKey: .status)
                    .flatMap(TranscriptSubagentStatus.init(rawValue:)) ?? .unknown,
                  startedMs: try c.decodeIfPresent(UInt64.self, forKey: .startedMs) ?? 0,
                  finishedMs: try c.decodeIfPresent(UInt64.self, forKey: .finishedMs),
                  durationMs: try c.decodeIfPresent(UInt64.self, forKey: .durationMs),
                  lastIntent: try c.decodeIfPresent(String.self, forKey: .lastIntent),
                  lastMs: try c.decodeIfPresent(UInt64.self, forKey: .lastMs),
                  hasTranscript: try c.decodeIfPresent(Bool.self, forKey: .hasTranscript) ?? false)
    }
}

/// Where a gitmoot review stands (`gitmoot run show`'s state and the verdict's decision).
public enum TranscriptReviewStatus: String, Sendable, Equatable {
    case queued, running, approved
    case changesRequested = "changes_requested"
    case blocked, failed, cancelled, unknown

    /// Queued or running: no verdict yet.
    public var isPending: Bool {
        switch self {
        case .queued, .running: return true
        case .approved, .changesRequested, .blocked, .failed, .cancelled, .unknown: return false
        }
    }
}

/// Where gitmoot runs a review: on the host (`local`), in a remote sandbox (`remote`), or not
/// known yet (gitmoot has not answered).
public enum TranscriptReviewLocation: String, Sendable, Equatable {
    case local, remote, unknown
}

/// A gitmoot review the agent requested (`gitmoot review request`), as the page's live
/// metadata like `TranscriptSubagent`: every one still pending, plus those that finished in
/// the newest turn.
public struct TranscriptReview: Decodable, Sendable, Equatable, Identifiable {
    /// gitmoot's run id, e.g. `local-review-review-router-18ee9537d62f231e-1`.
    public let runID: String
    /// `owner/repo`.
    public let repo: String?
    public let pullRequest: UInt64?
    public let headSHA: String?
    /// gitmoot's reviewer, e.g. `herdr-astra-review`.
    public let reviewer: String?
    public let model: String?
    public let status: TranscriptReviewStatus
    public let location: TranscriptReviewLocation
    /// `local` only: the host's name.
    public let machine: String?
    /// `remote` only: gitmoot's sandbox template, e.g. `gitmoot-omp-review-rust-v1`.
    public let sandbox: String?
    public let requestedMs: UInt64
    public let finishedMs: UInt64?
    /// The verdict's summary (owner only).
    public let summary: String?
    public let findings: UInt32?
    /// The review's own conversation can be paged (`agent.transcript` with `review`).
    public let hasTranscript: Bool

    public var id: String { runID }

    /// Finished: a final status, or gitmoot's finish time. `unknown` without one is a run
    /// gitmoot has not answered for yet (a review just requested): it stays with the pending.
    public var isFinished: Bool {
        if status.isPending { return false }
        return status != .unknown || finishedMs != nil
    }

    public init(runID: String, repo: String? = nil, pullRequest: UInt64? = nil, headSHA: String? = nil,
                reviewer: String? = nil, model: String? = nil, status: TranscriptReviewStatus,
                location: TranscriptReviewLocation = .unknown, machine: String? = nil, sandbox: String? = nil,
                requestedMs: UInt64, finishedMs: UInt64? = nil, summary: String? = nil,
                findings: UInt32? = nil, hasTranscript: Bool = false) {
        self.runID = runID
        self.repo = repo
        self.pullRequest = pullRequest
        self.headSHA = headSHA
        self.reviewer = reviewer
        self.model = model
        self.status = status
        self.location = location
        self.machine = machine
        self.sandbox = sandbox
        self.requestedMs = requestedMs
        self.finishedMs = finishedMs
        self.summary = summary
        self.findings = findings
        self.hasTranscript = hasTranscript
    }

    enum CodingKeys: String, CodingKey {
        case repo, reviewer, model, status, location, machine, sandbox, summary, findings
        case runID = "run_id"
        case pullRequest = "pull_request"
        case headSHA = "head_sha"
        case requestedMs = "requested_ms"
        case finishedMs = "finished_ms"
        case hasTranscript = "has_transcript"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(runID: try c.decode(String.self, forKey: .runID),
                  repo: try c.decodeIfPresent(String.self, forKey: .repo),
                  pullRequest: try c.decodeIfPresent(UInt64.self, forKey: .pullRequest),
                  headSHA: try c.decodeIfPresent(String.self, forKey: .headSHA),
                  reviewer: try c.decodeIfPresent(String.self, forKey: .reviewer),
                  model: try c.decodeIfPresent(String.self, forKey: .model),
                  status: try c.decodeIfPresent(String.self, forKey: .status)
                    .flatMap(TranscriptReviewStatus.init(rawValue:)) ?? .unknown,
                  location: try c.decodeIfPresent(String.self, forKey: .location)
                    .flatMap(TranscriptReviewLocation.init(rawValue:)) ?? .unknown,
                  machine: try c.decodeIfPresent(String.self, forKey: .machine),
                  sandbox: try c.decodeIfPresent(String.self, forKey: .sandbox),
                  requestedMs: try c.decodeIfPresent(UInt64.self, forKey: .requestedMs) ?? 0,
                  finishedMs: try c.decodeIfPresent(UInt64.self, forKey: .finishedMs),
                  summary: try c.decodeIfPresent(String.self, forKey: .summary),
                  findings: try c.decodeIfPresent(UInt32.self, forKey: .findings),
                  hasTranscript: try c.decodeIfPresent(Bool.self, forKey: .hasTranscript) ?? false)
    }
}

/// Shared human-readable elapsed/completed duration formatter for chat work blocks, subagent
/// rows, gitmoot reviews, and CI checks so wording and rounding never drift across surfaces.
public enum TranscriptDuration {
    public static func format(ms: UInt64) -> String {
        let seconds = ms / 1000
        if seconds < 60 { return "\(max(seconds, 1)) s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
    }
}

/// The reviews card's header counts. `unknown` with no finish time is a run gitmoot has not
/// answered for yet: it may already be running, so it is counted as pending, never as queued.
public struct TranscriptReviewCounts: Equatable, Sendable {
    public let running: Int
    public let queued: Int
    /// Requested, but gitmoot has not reported a state yet.
    public let unconfirmed: Int
    public let finished: Int

    public init(_ reviews: [TranscriptReview]) {
        running = reviews.filter { $0.status == .running }.count
        queued = reviews.filter { $0.status == .queued }.count
        unconfirmed = reviews.filter { !$0.isFinished && !$0.status.isPending }.count
        finished = reviews.filter(\.isFinished).count
    }
}

/// Result of `agent.transcript` (`type: "agent_transcript"`), entries oldest first.
public struct AgentTranscriptPage: Decodable, Sendable, Equatable {
    public let agent: String?
    public let paneID: String?
    public let sessionID: String?
    public let entries: [TranscriptEntry]
    /// Cursor for the next older page; nil once the page reached the first turn.
    public let before: String?
    /// Pass back as `after` to fetch what was appended since this page.
    public let after: String?
    public let pendingAsk: TranscriptPendingAsk?
    public let working: TranscriptWorking?
    public let compacting: TranscriptCompacting?
    public let model: TranscriptModel?
    public let plan: [TranscriptPlanItem]?
    public let recap: TranscriptRecap?
    /// The subagents omp's `task` tool spawned (running, and finished this turn); nil when none.
    public let subagents: [TranscriptSubagent]?
    /// The gitmoot reviews the agent requested (pending, and finished this turn); nil when none.
    public let reviews: [TranscriptReview]?
    /// CI / check summaries for PRs and GitHub Actions workflow runs referenced by the agent's
    /// tool calls (owner only; newest first, at most 5); nil when none.
    public let ciChecks: [TranscriptCiCheck]?
    /// On an `after` page, the ids of the entries herdr re-sent from before the cursor (origin
    /// marks, steps whose status changed) rather than appended since; every other entry is
    /// new. nil from a herdr that does not say (see `TranscriptStore.mergeAfter`).
    public let resent: [String]?
    /// The request asked for `relay` entries (`HerdrClient` sets it; not on the wire). A
    /// snapshot fetched without them is reloaded once the client learns the server offers
    /// them (`TranscriptStore`).
    public internal(set) var askedForRelays = false

    public init(agent: String? = nil, paneID: String? = nil, sessionID: String? = nil,
                entries: [TranscriptEntry], before: String? = nil, after: String? = nil,
                pendingAsk: TranscriptPendingAsk? = nil, working: TranscriptWorking? = nil,
                compacting: TranscriptCompacting? = nil,
                model: TranscriptModel? = nil, plan: [TranscriptPlanItem]? = nil,
                recap: TranscriptRecap? = nil, subagents: [TranscriptSubagent]? = nil,
                reviews: [TranscriptReview]? = nil, ciChecks: [TranscriptCiCheck]? = nil,
                resent: [String]? = nil) {
        self.agent = agent
        self.paneID = paneID
        self.sessionID = sessionID
        self.entries = entries
        self.before = before
        self.after = after
        self.pendingAsk = pendingAsk
        self.working = working
        self.compacting = compacting
        self.model = model
        self.plan = plan
        self.recap = recap
        self.subagents = subagents
        self.reviews = reviews
        self.ciChecks = ciChecks
        self.resent = resent
    }

    enum CodingKeys: String, CodingKey {
        case agent, entries, before, after, working, compacting, model, plan, recap, subagents, reviews, resent
        case paneID = "pane_id"
        case sessionID = "session_id"
        case pendingAsk = "pending_ask"
        case ciChecks = "ci_checks"
    }
}

/// Why `agent.transcript` produced no page.
public enum AgentTranscriptError: Error, Equatable, Sendable {
    case agentNotFound
    /// Not an omp agent, or herdr knows no session file for it; the Terminal view stays.
    case unsupported
    /// The session file is unreadable right now, or not written yet.
    case unavailable
    /// The server knew the conversation, but its file is nowhere on the machine any more.
    case conversationMissing
    /// The cursor is unknown to the server; restart from the newest page.
    case cursorExpired
    /// `subagent` names no subagent conversation of this agent (or the reader is a guest).
    case subagentNotFound
    /// `review` names no gitmoot review this agent requested (or the reader is a guest).
    case reviewNotFound
    /// gitmoot is not installed or the review's transcript could not be read right now.
    case reviewUnavailable
    /// `topic` names no topic of this agent (`topic_not_found`).
    case topicNotFound
}

/// Result of `agent.answer`. `sentUnconfirmed`: the keys reached omp's question UI but
/// herdr could not see the selection land; the next transcript refresh tells.
public enum AgentAnswerStatus: String, Decodable, Sendable, Equatable {
    case answered
    case sentUnconfirmed = "sent_unconfirmed"
}

struct AgentAnswerResult: Decodable {
    let status: AgentAnswerStatus
}

/// Result of `agent.answer_form` (`type: "ask_form_answered"`): what omp recorded.
public struct AgentAnswerFormResult: Decodable, Sendable, Equatable {
    /// `answered`: omp's result matched what herdr typed. `sentUnconfirmed`: the keys went in
    /// but the result did not show in time, or differs; the next refresh tells.
    public let status: AgentAnswerStatus
    /// omp's `details.answers` (empty when the result has not arrived).
    public let answers: [AskFormAnswer]

    public init(status: AgentAnswerStatus, answers: [AskFormAnswer]) {
        self.status = status
        self.answers = answers
    }

    enum CodingKeys: String, CodingKey { case status, answers }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = (try c.decodeIfPresent(String.self, forKey: .status)).flatMap(AgentAnswerStatus.init(rawValue:))
            ?? .answered
        answers = try c.decodeIfPresent([AskFormAnswer].self, forKey: .answers) ?? []
    }
}

/// Why `agent.answer_form` did not answer.
public enum AgentAnswerFormError: Error, Sendable, Equatable {
    /// Already answered, timed out or cancelled (`ask_not_pending`).
    case notPending
    /// herdr refused a value (`ask_form_invalid`): `field` is the text before the message's
    /// first ": ", which names a field when the form has one by that name
    /// (`AskFormDraft.reject`); field names are any text, spaces included.
    case invalid(field: String?, reason: String)
    /// omp's terminal form is no longer in its starting state, e.g. someone is answering it
    /// in the Terminal (`ask_form_moved`).
    case moved
    /// The form has controls herdr cannot drive (`ask_unsupported`).
    case unsupported
    /// Any other refusal (`forbidden`, `guest_forbidden`, an unknown agent…).
    case refused(APIError)

    init(_ error: APIError) {
        switch error.code {
        case "ask_not_pending": self = .notPending
        case "ask_form_moved": self = .moved
        case "ask_unsupported": self = .unsupported
        case "ask_form_invalid":
            // herdr's message is "<field name>: <reason>".
            if let colon = error.message.range(of: ": "), colon.lowerBound > error.message.startIndex {
                self = .invalid(field: String(error.message[..<colon.lowerBound]),
                                reason: String(error.message[colon.upperBound...]))
                return
            }
            self = .invalid(field: nil, reason: error.message)
        default: self = .refused(error)
        }
    }

    /// The server's error code.
    public var code: String {
        switch self {
        case .notPending: return "ask_not_pending"
        case .invalid: return "ask_form_invalid"
        case .moved: return "ask_form_moved"
        case .unsupported: return "ask_unsupported"
        case .refused(let error): return error.code
        }
    }

    /// The person can still answer by hand in the Terminal view: herdr cannot drive the form,
    /// or refused a value only the Terminal can enter (a textarea answer too long for omp's
    /// editor, a form whose first field is a textarea: "…; answer in the terminal").
    public var asksForTerminalAnswer: Bool {
        switch self {
        case .moved, .unsupported: return true
        case .invalid(_, let reason): return reason.hasSuffix("answer in the terminal")
        case .notPending, .refused: return false
        }
    }
}

extension APIError {
    /// `agent.answer` could not drive omp's question UI (an older omp, or the selector is not
    /// on screen); the person can still answer by hand in the Terminal view.
    public var asksForTerminalAnswer: Bool {
        code == "ask_unsupported" || code == "ask_ui_not_found"
    }
}

/// Result of `agent.dismiss_ask`: herdr pressed Esc on omp's pending ask, whose tool result
/// then reads cancelled.
public struct AgentDismissAskResult: Decodable, Sendable, Equatable {
    public let dismissed: Bool

    public init(dismissed: Bool) {
        self.dismissed = dismissed
    }
}

/// Why `agent.dismiss_ask` did not dismiss.
public enum AgentDismissAskError: Error, Sendable, Equatable {
    /// The ask is gone (answered, timed out, cancelled) or a newer ask replaced it
    /// (`ask_not_pending`, `ask_mismatch`): the transcript already has the outcome.
    case alreadyAnswered(code: String)
    /// Any other refusal (`forbidden`, `guest_forbidden`, an unknown agent…).
    case refused(APIError)

    /// The codes herdr answers with when the ask is no longer the pending one.
    static let alreadyAnsweredCodes: Set<String> = ["ask_not_pending", "ask_mismatch"]

    init(_ error: APIError) {
        self = Self.alreadyAnsweredCodes.contains(error.code) ? .alreadyAnswered(code: error.code) : .refused(error)
    }

    /// The server's error code.
    public var code: String {
        switch self {
        case .alreadyAnswered(let code): return code
        case .refused(let error): return error.code
        }
    }
}
