import Foundation

/// Delivery and appearance in the transcript are different facts. In particular, writing
/// bytes to a terminal is not confirmation that the agent accepted a prompt.
public enum TranscriptSendState: Sendable, Equatable {
    case sending
    case submitted
    case unconfirmed
    case notDelivered(String)
    case previousSession
    /// Still unmatched a minute after the request returned, or after the agent finished a
    /// later turn: no longer pending. It still matches if the prompt shows up after all.
    case notSeen

    public init(rejection error: APIError) {
        switch PromptRejection(error) {
        case .notDelivered: self = .notDelivered(error.message)
        case .submittedStatusUnknown: self = .submitted
        default: self = .unconfirmed
        }
    }
}

public struct TranscriptOutgoingMessage: Identifiable, Sendable, Equatable {
    public let id: String
    public let text: String
    public let author: TranscriptAuthor
    public fileprivate(set) var state: TranscriptSendState
    public fileprivate(set) var files: [TranscriptAttachment]
    fileprivate var wireText: String
    fileprivate var existingPromptIDs: Set<String>
    fileprivate var sessionID: String?
    fileprivate var baselineReady: Bool
    /// False while an attachment batch is still uploading and its final Gram-encoded
    /// `wireText` has not been set yet via `update(_:state:wireText:)`. Keeps staged
    /// attachment bubbles ineligible to match unrelated plain-text captions before handoff.
    fileprivate var wireReady: Bool
    /// When the prompt request returned (`submitted` or `unconfirmed`); the minute before
    /// demotion counts from here, so a long attachment upload does not use it up.
    fileprivate var handedOverAt: Date?
    /// True once a live refresh (or handover on a live working snapshot) observed the agent
    /// actively working while this message was awaiting record. The next live idle refresh
    /// resets `handedOverAt` to that transition time instead of expiring across a polling gap.
    fileprivate var seenWorking = false
    /// True once recovery can no longer safely attribute this send to a single unsubmitted
    /// prompt — for example after `cursor_expired` during a session rollover, or when another
    /// reconcilable outgoing message shares the same normalized wire text and author. Keeps
    /// `canRecoverUnsubmitted` disabled without blocking normal transcript reconciliation.
    fileprivate var recoveryInvalidated = false
    /// A prompt this message did not match was recorded after it was sent; the end of
    /// that turn means this one was not recorded as sent.
    fileprivate var laterPromptSeen = false
}

/// A local display buffer, never a retry queue. Reconciliation consumes each new prompt
/// at most once, so two identical sends cannot both disappear when only one is recorded.
/// Matching says only that the text is now in the transcript, not which device wrote it.
/// Text is compared as the agent records it: trimmed, with CRLF and CR read as LF.
public struct TranscriptOutbox: Sendable, Equatable {
    public private(set) var messages: [TranscriptOutgoingMessage] = []
    public private(set) var recordedPromptIDs: Set<String> = []
    /// Outgoing message IDs that `reconcile` positively matched against a real user entry
    /// in the transcript. Discarded or previous-session bubbles are never added here.
    public private(set) var matchedOutgoingIDs: Set<String> = []
    private var lastSessionID: String?

    public init() {}

    @discardableResult
    public mutating func stage(text: String, author: TranscriptAuthor,
                               entries: [TranscriptEntry], sessionID: String?, baselineReady: Bool = true,
                               files: [TranscriptAttachment] = [],
                               recoveryInvalidated: Bool = false) -> String {
        let id = UUID().uuidString
        let existing = Set(entries.compactMap { entry -> String? in
            if case .user = entry.kind { return entry.id }
            return nil
        })
        let wireReady = files.isEmpty
        var invalidated = recoveryInvalidated
        if wireReady,
           invalidateSameTextRecovery(normalizedText: Self.normalized(text), author: author, sessionID: sessionID) {
            invalidated = true
        }
        messages.append(TranscriptOutgoingMessage(id: id, text: text, author: author,
                                                 state: .sending, files: files, wireText: text,
                                                 existingPromptIDs: existing, sessionID: sessionID,
                                                 baselineReady: baselineReady, wireReady: wireReady,
                                                 recoveryInvalidated: invalidated))
        return id
    }

    /// Updates an outgoing message's delivery receipt state. Payload handoff (for staged
    /// attachment batches) is separate via `markWireReady(_:wireText:baselineEntries:)` so
    /// a payload can never become matchable without capturing its transcript boundary.
    /// `.previousSession` is terminal: a delayed receipt from an older session cannot
    /// reactivate an entry in a replacement session.
    public mutating func update(_ id: String, state: TranscriptSendState,
                                now: Date = Date(), working: Bool = false) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        if case .previousSession = messages[index].state { return }
        messages[index].state = state
        switch state {
        case .submitted, .unconfirmed:
            if messages[index].handedOverAt == nil { messages[index].handedOverAt = now }
            if working { messages[index].seenWorking = true }
        default:
            break
        }
    }

    /// True ONLY when `id` is still an active, baselined, wire-ready `.unconfirmed` entry in
    /// the current session whose recovery has not been invalidated (not matched, discarded,
    /// demoted, invalidated by `cursor_expired` or same-text ambiguity, or rolled into a
    /// previous session).
    public func canRecoverUnsubmitted(_ id: String) -> Bool {
        guard let message = messages.first(where: { $0.id == id }) else { return false }
        guard message.state == .unconfirmed,
              message.baselineReady,
              message.wireReady,
              !message.recoveryInvalidated else { return false }
        if let messageSession = message.sessionID, let currentSession = lastSessionID,
           messageSession != currentSession {
            return false
        }
        return true
    }

    /// Disables inline `Press Enter` recovery for all currently tracked outgoing messages
    /// after `cursor_expired` invalidates the live cursor baseline (for example when a pane
    /// rolls over to a replacement session). Preserves `baselineReady` so ordinary transcript
    /// reconciliation still clears matching bubbles on a same-session reload.
    public mutating func invalidateRecoveryBaselines() {
        for index in messages.indices {
            messages[index].recoveryInvalidated = true
        }
    }

    /// Records the actual wire payload (e.g. Gram-encoded attachment prompt) right before
    /// handoff and establishes its transcript send boundary from `baselineEntries`, so any
    /// earlier prompt recorded during upload cannot match this send.
    public mutating func markWireReady(_ id: String, wireText: String,
                                       baselineEntries: [TranscriptEntry]) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[index].wireText = wireText
        if !messages[index].wireReady {
            messages[index].wireReady = true
            for entry in baselineEntries {
                if case .user = entry.kind { messages[index].existingPromptIDs.insert(entry.id) }
            }
        }
        if let parsed = GramAttachmentPrompt.parse(wireText) { messages[index].files = parsed.files }
        if messages[index].isReconcilable,
           invalidateSameTextRecovery(normalizedText: Self.normalized(wireText),
                                      author: messages[index].author,
                                      sessionID: messages[index].sessionID,
                                      excluding: id) {
            messages[index].recoveryInvalidated = true
        }
    }

    public mutating func prepare(_ id: String, entries: [TranscriptEntry], sessionID: String?) {
        guard let index = messages.firstIndex(where: { $0.id == id }), !messages[index].baselineReady else { return }
        messages[index].existingPromptIDs = Set(entries.compactMap { entry -> String? in
            if case .user = entry.kind { return entry.id }
            return nil
        })
        messages[index].sessionID = sessionID
        messages[index].baselineReady = true
    }

    /// Removes a staged optimistic message without recording a transcript match (for example
    /// when a Chat send proceeds without a transcript snapshot baseline).
    public mutating func discard(_ id: String) {
        messages.removeAll { $0.id == id }
    }

    public mutating func reconcile(_ entries: [TranscriptEntry], sessionID: String?) {
        if let previous = lastSessionID, let current = sessionID, previous != current {
            recordedPromptIDs.removeAll(keepingCapacity: true)
            matchedOutgoingIDs.removeAll(keepingCapacity: true)
        }
        if let sessionID { lastSessionID = sessionID }
        for index in messages.indices {
            if case .notDelivered = messages[index].state { continue }
            if let before = messages[index].sessionID, let now = sessionID, before != now {
                // Keep the user's text available, but never match or resend it into a
                // replacement session merely because the same words appear there.
                messages[index].state = .previousSession
            }
        }
        for entry in entries {
            switch entry.kind {
            case .user(let text, let author, _):
                guard !recordedPromptIDs.contains(entry.id) else { continue }
                let recorded = Self.normalized(text)
                if let index = messages.firstIndex(where: { message in
                    message.isReconcilable
                        && message.baselineReady && message.wireReady
                        && !message.existingPromptIDs.contains(entry.id)
                        && Self.normalized(message.wireText) == recorded && message.author == author
                }) {
                    recordedPromptIDs.insert(entry.id)
                    matchedOutgoingIDs.insert(messages[index].id)
                    messages.remove(at: index)
                    invalidateSameTextRecovery(normalizedText: recorded, author: author, sessionID: sessionID)
                    continue
                }
                for index in messages.indices where messages[index].isAwaitingRecord
                    && !messages[index].existingPromptIDs.contains(entry.id) {
                    messages[index].laterPromptSeen = true
                }
            case .turnEnd:
                for index in messages.indices where messages[index].isAwaitingRecord
                    && messages[index].laterPromptSeen {
                    messages[index].state = .notSeen
                }
            default:
                continue
            }
        }
    }

    /// Demotes a prompt still unmatched `after` seconds after its request returned.
    ///
    /// While `working` is true on a live refresh, a queued follow-up cannot appear in the
    /// transcript until the current turn ends, so the unseen clock pauses. On the observed
    /// live working → idle transition (`refreshSucceeded && !working && seenWorking`), the
    /// post-turn window starts at `now` so a background/polling gap does not immediately
    /// demote on the first idle sample. When refreshes fail (`refreshSucceeded == false`),
    /// the clock is never reset so unmatched sends retain a bounded expiry.
    /// Returns whether anything changed.
    @discardableResult
    public mutating func demoteUnseen(now: Date, after: TimeInterval = TranscriptOutbox.unseenAfter,
                                      working: Bool = false, refreshSucceeded: Bool = true) -> Bool {
        var changed = false
        for index in messages.indices where messages[index].isAwaitingRecord {
            guard let since = messages[index].handedOverAt else { continue }
            if working && refreshSucceeded {
                messages[index].seenWorking = true
                if now > since { messages[index].handedOverAt = now }
                continue
            }
            if refreshSucceeded && messages[index].seenWorking {
                messages[index].seenWorking = false
                if now > since { messages[index].handedOverAt = now }
                continue
            }
            guard now.timeIntervalSince(since) >= after else { continue }
            messages[index].state = .notSeen
            changed = true
        }
        return changed
    }

    /// How long a returned prompt may stay unmatched before it stops reading as pending.
    public static let unseenAfter: TimeInterval = 60

    /// Marks every reconcilable, wire-ready outgoing message matching `(normalizedText, author)`
    /// (in the same session when both have a session ID) as `recoveryInvalidated = true`,
    /// excluding `excludedID` when provided. Returns `true` whenever at least one conflicting
    /// peer existed so a newly staged/ready message is invalidated too.
    @discardableResult
    private mutating func invalidateSameTextRecovery(normalizedText: String,
                                                     author: TranscriptAuthor,
                                                     sessionID: String? = nil,
                                                     excluding excludedID: String? = nil) -> Bool {
        var foundConflict = false
        for index in messages.indices {
            if let excludedID, messages[index].id == excludedID { continue }
            guard messages[index].isReconcilable,
                  messages[index].wireReady,
                  messages[index].author == author,
                  Self.normalized(messages[index].wireText) == normalizedText else { continue }
            if let sessionID, let messageSession = messages[index].sessionID, messageSession != sessionID {
                continue
            }
            messages[index].recoveryInvalidated = true
            foundConflict = true
        }
        return foundConflict
    }

    /// The text as the agent records a submitted prompt: trimmed of surrounding spaces and
    /// newlines, with CRLF and a lone CR read as LF.
    static func normalized(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        var afterCR = false
        for scalar in text.unicodeScalars {
            if scalar == "\n", afterCR {
                afterCR = false
                continue
            }
            afterCR = scalar == "\r"
            scalars.append(afterCR ? "\n" : scalar)
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private extension TranscriptOutgoingMessage {
    /// The request returned and the prompt is not in the transcript yet.
    var isAwaitingRecord: Bool {
        switch state {
        case .submitted, .unconfirmed: return baselineReady
        default: return false
        }
    }

    /// True while this outgoing message can still participate in transcript reconciliation
    /// (not failed before delivery and not rolled into an earlier session).
    var isReconcilable: Bool {
        switch state {
        case .notDelivered, .previousSession: return false
        case .sending, .submitted, .unconfirmed, .notSeen: return true
        }
    }
}
