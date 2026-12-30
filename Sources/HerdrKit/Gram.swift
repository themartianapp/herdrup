import Foundation

// Wire types for herdr's `gram.*` methods — the owner<->agent message channel.
// Field names mirror the server schema (src/api/schema/gram.rs::GramMessageInfo)
// so the app decodes it byte-for-byte. The app is the OWNER: it reads the owner
// view (`gram.list` with no caller pane), posts to agents (`gram.post`), and
// marks messages read (`gram.mark_read`). `gram.send`/`gram.grab` are agent-side
// (the `herdr gram` CLI) and are intentionally not modelled here.

/// Which way a gram message flows.
public enum GramDirection: String, Decodable, Sendable, Equatable {
    case agentToOwner = "agent_to_owner"
    case ownerToAgent = "owner_to_agent"
}

/// A gram-specific client failure that isn't a server `APIError`.
public enum GramError: Error, Equatable, CustomStringConvertible {
    /// `gram.get_file` returned data that was not valid base64 (should not happen).
    case invalidFileData
    /// The file exceeds the caller's size cap (e.g., thumbnail prefetch cap).
    case fileTooLarge
    public var description: String {
        switch self {
        case .invalidFileData:
            return "the server returned file data that could not be decoded"
        case .fileTooLarge:
            return "the file exceeds the download size limit"
        }
    }
}

/// Metadata for a file attached to a gram message. The bytes are fetched
/// separately with `gramGetFile`; this is only what's needed to show and verify
/// it. Mirrors src/api/schema/gram.rs::GramFileInfo.
public struct GramFile: Decodable, Sendable, Equatable {
    public let name: String
    public let size: UInt64
    public let mime: String
    public let sha256: String

    /// A human-readable size, e.g. "12 KB" or "1.3 MB".
    public var displaySize: String { Self.displaySize(of: size) }

    /// An `image/*` attachment: the feed draws it as a picture card.
    public var isImage: Bool { mime.lowercased().hasPrefix("image/") }

    public init(name: String, size: UInt64, mime: String, sha256: String) {
        self.name = name
        self.size = size
        self.mime = mime
        self.sha256 = sha256
    }

    /// Format a byte count for display. Static so a not-yet-uploaded local file
    /// (which has no `GramFile` yet) can use the same rendering.
    public static func displaySize(of size: UInt64) -> String {
        let bytes = Double(size)
        if bytes < 1024 { return "\(size) B" }
        if bytes < 1024 * 1024 { return String(format: "%.0f KB", bytes / 1024) }
        return String(format: "%.1f MB", bytes / (1024 * 1024))
    }

    /// A one-line preview of an attachment the store expired: "<name> (expired)".
    public static func expiredPreview(of name: String) -> String {
        "\(name) (expired)"
    }
}

/// Snapshot of the message a Gram post replies to, taken by the server at post time.
/// Mirrors `src/api/schema/gram.rs::GramReplyPreview`.
public struct GramReplyPreview: Codable, Hashable, Sendable {
    public let id: String
    public let from: String
    public let textExcerpt: String
    public let hasFile: Bool

    public init(id: String, from: String, textExcerpt: String, hasFile: Bool = false) {
        self.id = id
        self.from = from
        self.textExcerpt = textExcerpt
        self.hasFile = hasFile
    }

    enum CodingKeys: String, CodingKey {
        case id, from
        case textExcerpt = "text_excerpt"
        case hasFile = "has_file"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        from = try c.decode(String.self, forKey: .from)
        textExcerpt = try c.decode(String.self, forKey: .textExcerpt)
        hasFile = try c.decodeIfPresent(Bool.self, forKey: .hasFile) ?? false
    }

    /// Sender name formatted for compact reply headers ("You" for owner posts, else bare agent name).
    public var senderDisplayName: String {
        from == "owner" ? "You" : GramMessage.agentName(from: from)
    }

    /// Single-line snippet for quoted headers: the excerpt, or "Attachment" when file-only.
    public var displayExcerpt: String {
        let trimmed = textExcerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return hasFile ? "Attachment" : ""
    }

    /// Synthesizes a fallback preview from an already-loaded message when a reply carries
    /// `replyTo` without a server-supplied `replyPreview`.
    public static func from(message: GramMessage) -> GramReplyPreview {
        let collapsed = message.text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let excerpt: String
        if !collapsed.isEmpty {
            excerpt = String(collapsed.prefix(120))
        } else {
            excerpt = message.attachmentPreview ?? ""
        }
        return GramReplyPreview(
            id: message.id,
            from: message.from,
            textExcerpt: excerpt,
            hasFile: message.file != nil || message.expiredFile != nil
        )
    }
}

/// Delivery state of an agent notification triggered by an owner Gram post.
/// Mirrors `src/api/schema/gram.rs::GramNotificationState`, decoding any future wire
/// strings into `.unknown(String)` so newer daemons never break decoding.
public enum GramNotificationState: Codable, Hashable, Sendable {
    case pending
    case deliveredInbox
    case deliveredPrompt
    case agentBlocked
    case agentOffline
    case noTarget
    case failed
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .pending: return "pending"
        case .deliveredInbox: return "delivered_inbox"
        case .deliveredPrompt: return "delivered_prompt"
        case .agentBlocked: return "agent_blocked"
        case .agentOffline: return "agent_offline"
        case .noTarget: return "no_target"
        case .failed: return "failed"
        case .unknown(let value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "pending": self = .pending
        case "delivered_inbox": self = .deliveredInbox
        case "delivered_prompt": self = .deliveredPrompt
        case "agent_blocked": self = .agentBlocked
        case "agent_offline": self = .agentOffline
        case "no_target": self = .noTarget
        case "failed": self = .failed
        default: self = .unknown(rawValue)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Notification delivery status attached to an `owner_to_agent` Gram message.
/// Mirrors `src/api/schema/gram.rs::GramNotificationStatus`.
public struct GramNotificationStatus: Codable, Hashable, Sendable {
    public let status: GramNotificationState
    public let target: String?
    public let via: String?
    public let detail: String?
    public let updatedUnixMs: UInt64

    public init(
        status: GramNotificationState,
        target: String? = nil,
        via: String? = nil,
        detail: String? = nil,
        updatedUnixMs: UInt64 = 0
    ) {
        self.status = status
        self.target = target
        self.via = via
        self.detail = detail
        self.updatedUnixMs = updatedUnixMs
    }

    enum CodingKeys: String, CodingKey {
        case status, target, via, detail
        case updatedUnixMs = "updated_unix_ms"
    }

    /// Bare agent name for display, or nil when no target was recorded.
    public var targetDisplayName: String? {
        guard let target, !target.isEmpty else { return nil }
        return GramMessage.agentName(from: target)
    }

    /// Whether delivery is still in flight on the daemon.
    public var isPending: Bool { status == .pending }

    /// Status line split into a semibold lead word and its trailing detail, matching
    /// `GramRow`'s existing `"Delivered to …"` / `"Grabbed by …"` formatting.
    public var displayParts: (lead: String, rest: String) {
        switch status {
        case .pending:
            if let name = targetDisplayName { return ("Notifying", "\(name)…") }
            return ("Notifying…", "")
        case .deliveredInbox:
            if let name = targetDisplayName { return ("Notified", "\(name) via inbox") }
            return ("Notified", "via inbox")
        case .deliveredPrompt:
            if let name = targetDisplayName { return ("Notified", "\(name) in terminal") }
            return ("Notified", "in terminal")
        case .agentBlocked:
            if let name = targetDisplayName { return ("Saved", "· \(name) blocked on dialog") }
            return ("Saved", "· blocked on dialog")
        case .agentOffline:
            if let name = targetDisplayName { return ("Saved", "· \(name) offline") }
            return ("Saved", "· offline")
        case .noTarget:
            return ("Saved", "· not from a live agent")
        case .failed:
            return ("Saved", "· notification failed")
        case .unknown:
            return ("Saved", "")
        }
    }
}

/// One gram message as returned by the server.
public struct GramMessage: Decodable, Identifiable, Sendable, Equatable {
    public let id: String
    public let direction: GramDirection
    /// Sender identity: an agent's name/identity for `agentToOwner`, or "owner".
    public let from: String
    /// For `ownerToAgent`: the addressed agent (direct), or nil for the shared
    /// grab-queue. Always nil for `agentToOwner`.
    public let to: String?
    public let text: String
    /// The agent that claimed a shared-queue item; nil while unclaimed.
    public let grabbedBy: String?
    public let grabbedUnixMs: UInt64?
    public let createdUnixMs: UInt64
    /// The owner has viewed this `agentToOwner` message. `var` so the app can flip
    /// it locally for an optimistic update after `gram.mark_read` (the rest of the
    /// message is immutable / decode-only).
    public var readByOwner: Bool
    /// A file attached to this message, or nil. Fetch its bytes with `gramGetFile`.
    public let file: GramFile?
    /// The attachment the store's size budget expired (herdr#298): the message stays but
    /// its bytes are gone, so this is only what it was. Never openable; nil when `file` is
    /// present (a message with bytes is never also drawn as expired), and absent from
    /// daemons predating it.
    public let expiredFile: GramFile?
    /// The label of the federated machine `from` is relayed from, when `from` is
    /// `<alias>/<name>` and the daemon knows the alias's machine. Absent otherwise, and
    /// from daemons predating it.
    public let machineLabel: String?
    /// ID of the Gram message this post replies to, if any. Absent on older daemons.
    public let replyTo: String?
    /// Server-captured snapshot of the replied-to message. Absent on older daemons.
    public let replyPreview: GramReplyPreview?
    /// Delivery status of the agent notification triggered by this owner post.
    /// Absent on older daemons and non-notifying posts.
    public let notification: GramNotificationStatus?
    /// Server-computed hint naming the live agent target a reply to this message would
    /// reach; absent for non-agent scripts, offline senders, and older daemons.
    public let replyTarget: String?

    public init(id: String, direction: GramDirection, from: String, to: String? = nil, text: String,
                grabbedBy: String? = nil, grabbedUnixMs: UInt64? = nil, createdUnixMs: UInt64,
                readByOwner: Bool, file: GramFile? = nil, expiredFile: GramFile? = nil,
                machineLabel: String? = nil, replyTo: String? = nil,
                replyPreview: GramReplyPreview? = nil, notification: GramNotificationStatus? = nil,
                replyTarget: String? = nil) {
        self.id = id
        self.direction = direction
        self.from = from
        self.to = to
        self.text = text
        self.grabbedBy = grabbedBy
        self.grabbedUnixMs = grabbedUnixMs
        self.createdUnixMs = createdUnixMs
        self.readByOwner = readByOwner
        self.file = file
        self.expiredFile = file == nil ? expiredFile : nil
        self.machineLabel = machineLabel
        self.replyTo = replyTo
        self.replyPreview = replyPreview
        self.notification = notification
        self.replyTarget = replyTarget
    }

    enum CodingKeys: String, CodingKey {
        case id, direction, from, to, text, file
        case expiredFile = "expired_file"
        case grabbedBy = "grabbed_by"
        case grabbedUnixMs = "grabbed_unix_ms"
        case createdUnixMs = "created_unix_ms"
        case readByOwner = "read_by_owner"
        case machineLabel = "machine_label"
        case replyTo = "reply_to"
        case replyPreview = "reply_preview"
        case notification
        case replyTarget = "reply_target"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        direction = try c.decode(GramDirection.self, forKey: .direction)
        from = try c.decode(String.self, forKey: .from)
        to = try c.decodeIfPresent(String.self, forKey: .to)
        text = try c.decode(String.self, forKey: .text)
        grabbedBy = try c.decodeIfPresent(String.self, forKey: .grabbedBy)
        grabbedUnixMs = try c.decodeIfPresent(UInt64.self, forKey: .grabbedUnixMs)
        createdUnixMs = try c.decode(UInt64.self, forKey: .createdUnixMs)
        readByOwner = try c.decode(Bool.self, forKey: .readByOwner)
        file = try c.decodeIfPresent(GramFile.self, forKey: .file)
        expiredFile = try file == nil ? c.decodeIfPresent(GramFile.self, forKey: .expiredFile) : nil
        machineLabel = try c.decodeIfPresent(String.self, forKey: .machineLabel)
        replyTo = try c.decodeIfPresent(String.self, forKey: .replyTo)
        replyPreview = try c.decodeIfPresent(GramReplyPreview.self, forKey: .replyPreview)
        notification = try c.decodeIfPresent(GramNotificationStatus.self, forKey: .notification)
        replyTarget = try c.decodeIfPresent(String.self, forKey: .replyTarget)
    }

    /// Resolves the quoted reply preview for this message: prefers the server-provided
    /// `replyPreview`, falling back to synthesizing one when `replyTo` matches a loaded
    /// message in the O(1) lookup table snapshotted for a feed render pass.
    public func resolvedReplyPreview(in messagesByID: [String: GramMessage]) -> GramReplyPreview? {
        if let replyPreview { return replyPreview }
        guard let replyTo, let parent = messagesByID[replyTo] else {
            return nil
        }
        return GramReplyPreview.from(message: parent)
    }

    /// Header label for the composer's reply banner when replying to this message.
    ///
    /// Consults any explicit `@recipient` active in the draft (or preserved for an attachment
    /// retry) first, then the server's `replyTarget` hint so replying to your own direct Gram,
    /// a renamed agent, or a same-named agent on another machine shows the actual target
    /// (e.g. `"Replying to your message → alpha"`, `"Replying to scout → @builder"`, or
    /// `"Replying to london/scout → @paris/scout"`). Never claims an agent is offline.
    public func replyBannerTitle(explicitRecipient: String? = nil) -> String {
        let bareSender = isFromAgent ? senderAgentName : "your message"
        let explicit = explicitRecipient.flatMap { $0.isEmpty ? nil : $0 }
        let target = replyTarget.flatMap { $0.isEmpty ? nil : $0 }
        guard let destination = explicit ?? target else {
            return "Replying to \(bareSender)"
        }

        let defaultTarget = target ?? (isFromAgent ? from : nil)
        let sameAsSender = isFromAgent && destination.caseInsensitiveCompare(from) == .orderedSame
        let overridesDefault = defaultTarget.map {
            destination.caseInsensitiveCompare($0) != .orderedSame
        } ?? true
        if sameAsSender && !overridesDefault {
            return "Replying to \(bareSender)"
        }

        let destBare = Self.agentName(from: destination)
        let collidesWithSender = isFromAgent
            && destBare.caseInsensitiveCompare(bareSender) == .orderedSame
        let collidesWithDefault = overridesDefault && (defaultTarget.map {
            destBare.caseInsensitiveCompare(Self.agentName(from: $0)) == .orderedSame
        } ?? false)
        let authorLabel = collidesWithSender ? senderName : bareSender
        let destLabel = (collidesWithSender || collidesWithDefault) ? destination : destBare
        let marker = explicit != nil ? "@" : ""
        return "Replying to \(authorLabel) → \(marker)\(destLabel)"
    }

    /// Short recipient label for the composer placeholder while replying to this message.
    public var replyPlaceholderTarget: String {
        if let replyTarget, !replyTarget.isEmpty {
            return Self.agentName(from: replyTarget)
        }
        return isFromAgent ? senderAgentName : "your message"
    }

    /// The attachment as a one-line preview names it: the file's name, "<name> (expired)"
    /// for one the store expired, nil for none.
    public var attachmentPreview: String? {
        if let file { return file.name }
        return expiredFile.map { GramFile.expiredPreview(of: $0.name) }
    }

    /// The sender as people read it: a federated sender's machine label in place of its
    /// alias (`<machine_label>/<name>`), like agent rows; otherwise `from` unchanged.
    public var senderName: String {
        guard let slash = from.firstIndex(of: "/") else { return from }
        return FederatedName.display(from, machineID: String(from[..<slash]), machineLabel: machineLabel)
    }

    /// The sender's bare agent name, as avatars and the sender line show it: the part of a
    /// federated `from` after its last "/" (`<alias>/w1:p2/scout` → `scout`), else `from`.
    public var senderAgentName: String { Self.agentName(from: from) }

    /// The machine the sender runs on, for the "name · machine" sender line: the daemon's
    /// `machine_label`, else a federated `from`'s alias prefix, else nil (a local sender;
    /// the app knows its own machine's label).
    public var senderMachine: String? {
        if let machineLabel, !machineLabel.isEmpty { return machineLabel }
        guard let slash = from.firstIndex(of: "/"), slash != from.startIndex else { return nil }
        return String(from[..<slash])
    }

    /// The bare agent name of any routing name (`from`, `to`, `grabbedBy`): the part after
    /// the last "/". A name ending in "/" keeps itself rather than reading as empty.
    public static func agentName(from raw: String) -> String {
        guard let slash = raw.lastIndex(of: "/") else { return raw }
        let name = raw[raw.index(after: slash)...]
        return name.isEmpty ? raw : String(name)
    }

    /// A message an agent sent the owner (vs one the owner posted).
    public var isFromAgent: Bool { direction == .agentToOwner }

    /// A shared, still-open queue item the owner posted (any agent may claim).
    public var isOpenQueueItem: Bool {
        direction == .ownerToAgent && to == nil && grabbedBy == nil
    }

    /// An agent->owner message the owner has not yet read.
    public var isUnread: Bool { isFromAgent && !readByOwner }

    public var createdAt: Date { Date(timeIntervalSince1970: Double(createdUnixMs) / 1000.0) }
}

/// Preserves an explicit `@recipient` across a partially-failed multi-attachment Gram send
/// after the captioned file cleared `draft`, scoped to the reply parent active when the
/// batch started.
///
/// The composer's current `replyTo` selection is always authoritative: `resolve` never
/// resurrects a cancelled `replyTo` when `replyTo` is `nil` and never carries a preserved
/// recipient across a reply-parent change.
public struct PendingAttachmentRoute: Equatable, Sendable {
    public let to: String?
    public let replyTo: String?

    public init(to: String?, replyTo: String?) {
        self.to = to
        self.replyTo = replyTo
    }

    /// Resolves the active route for an attachment send attempt.
    ///
    /// Preserves `existing.to` only when `explicitDraftTo` is `nil` and `existing.replyTo`
    /// still matches the composer's current `replyTo`. Never resurrects `existing.replyTo`
    /// when `replyTo` is `nil` or changed.
    public static func resolve(
        existing: PendingAttachmentRoute?,
        explicitDraftTo: String?,
        replyTo: String?
    ) -> PendingAttachmentRoute {
        let preservedTo = (existing?.replyTo == replyTo) ? existing?.to : nil
        return PendingAttachmentRoute(
            to: explicitDraftTo ?? preservedTo,
            replyTo: replyTo
        )
    }
}

/// Pure generation-guarded state for tracking the active Gram composer send snapshot and
/// preserving an explicit `@recipient` across a partially-failed multi-attachment send
/// without ever clobbering an owner's in-flight edit or resurrecting a reply or recipient
/// the owner cancelled or changed while the send was in flight.
///
/// Tracks three independent ownership dimensions for an in-flight send:
/// - **Text ownership** (`draftModified` / `expectedDraft`): whether the owner edited the
///   composer draft text since Send was tapped. Editing only plain text prevents completion
///   from wiping the draft or clearing `replyingTo`, without clearing an unchanged preserved
///   `@recipient`.
/// - **Route ownership** (`routeModified`): whether the owner removed, replaced, blocked,
///   or explicitly cleared the active `@recipient` (or cancelled/switched reply). Prevents a
///   failed send from restoring a cleared recipient.
/// - **Reply ownership** (`replyModified`): whether the owner cancelled or switched
///   `replyingTo`. Prevents completion from clearing the new reply selection or restoring
///   the old reply's preserved route, without blocking consumption of an unchanged caption
///   that was already posted.
public struct GramAttachmentRouteState: Equatable, Sendable {
    /// Immutable snapshot captured at Send-tap time before awaiting a send pass.
    public struct Batch: Equatable, Sendable {
        public let route: PendingAttachmentRoute
        public let generation: UInt64

        public init(route: PendingAttachmentRoute, generation: UInt64) {
            self.route = route
            self.generation = generation
        }
    }

    private struct InFlightSend: Equatable, Sendable {
        let generation: UInt64
        let route: PendingAttachmentRoute
        /// Whether this send inherited an already-preserved recipient (`pending != nil`)
        /// rather than taking an explicit `@recipient` from the draft.
        let startedFromPreserved: Bool
        /// Exact draft text owned by this send (the initial draft, or `""` once
        /// `consumeDraftForSend` cleared it). Any live draft differing from this proves an
        /// owner text edit occurred since Send was tapped even when SwiftUI coalesces `.onChange`.
        var expectedDraft: String
        /// True once `consumeDraftForSend` programmatically cleared the draft for this send.
        var didConsumeDraft: Bool = false
        /// Text ownership lost (owner edited `draft` while this send was in flight).
        var draftModified: Bool = false
        /// Route/recipient ownership lost (owner removed/switched `@recipient`, introduced a
        /// blocked mention, cleared the preserved recipient, or cancelled/switched reply).
        var routeModified: Bool = false
        /// Reply-selection ownership lost (owner cancelled or switched `replyingTo`).
        var replyModified: Bool = false
    }

    private enum DraftDestination: Equatable, Sendable {
        case queue
        case agent(String)
        case blocked

        init(_ route: GramDraftRoute) {
            switch route {
            case .queue: self = .queue
            case .agent(let recipient): self = .agent(recipient.from)
            case .ambiguous, .unknown: self = .blocked
            }
        }

        func matches(_ other: DraftDestination) -> Bool {
            switch (self, other) {
            case (.queue, .queue), (.blocked, .blocked):
                return true
            case (.agent(let lhs), .agent(let rhs)):
                return lhs.caseInsensitiveCompare(rhs) == .orderedSame
            default:
                return false
            }
        }
    }

    public private(set) var pending: PendingAttachmentRoute?
    /// Monotonic counter incremented on every send start and explicit composer mutation
    /// (editing the draft while a send is in flight, changing or removing an explicit
    /// `@recipient`, cancelling or switching reply target, clearing preserved recipient,
    /// switching host/store).
    public private(set) var generation: UInt64 = 0
    /// Currently in-flight send (text-only or attachment batch), cleared on `finishSend`
    /// or `invalidate`.
    private var inFlight: InFlightSend?
    /// Last classified destination observed in the composer draft, reset to `.queue` when
    /// `consumeDraftForSend` programmatically empties `draft`.
    private var draftDestination: DraftDestination = .queue

    public init() {}

    private var activeRecipient: String? {
        if let inFlight, !inFlight.routeModified { return inFlight.route.to }
        return pending?.to
    }

    /// Decides whether `send()` may programmatically clear `draft` after a text-only post or
    /// the captioned first attachment succeeds.
    ///
    /// Returns `true` only when `currentDraft` is non-empty and the owner has not edited the
    /// draft text since Send was tapped (`!draftModified` and `currentDraft == expectedDraft`).
    /// Reply-selection or preserved-recipient changes that did not alter the draft text do NOT
    /// block consuming an already-posted caption. If `currentDraft` already differs (e.g. a
    /// same-frame SwiftUI edit before `.onChange` ran), marks text ownership lost immediately
    /// and returns `false` so completion never clobbers the owner's in-flight edit.
    public mutating func consumeDraftForSend(
        batch: Batch,
        currentDraft: String
    ) -> Bool {
        guard var send = inFlight, send.generation == batch.generation else { return false }
        guard !send.draftModified else { return false }
        if currentDraft != send.expectedDraft {
            send.draftModified = true
            inFlight = send
            generation &+= 1
            return false
        }
        guard !currentDraft.isEmpty else { return false }
        send.expectedDraft = ""
        send.didConsumeDraft = true
        inFlight = send
        draftDestination = .queue
        return true
    }

    /// Reconciles an owner draft edit (and its `GramDraftAddress.classify` route) against
    /// any active send or preserved attachment retry route.
    ///
    /// - A programmatic clear from `consumeDraftForSend` already updated `expectedDraft` to
    ///   `""` and `draftDestination` to `.queue`, so the resulting empty `.onChange` matches
    ///   expected text with no route transition and leaves state untouched.
    /// - While a send is in flight, an owner text edit (`text != expectedDraft`) marks text
    ///   ownership lost (`draftModified = true`) so completion never wipes the edited draft or
    ///   clears `replyingTo`, WITHOUT clearing a preserved `@recipient` when the effective
    ///   destination did not change (e.g. plain-text caption edit during a preserved retry).
    /// - Removing an explicit `@address` (`.agent -> .queue`), switching agents, or entering a
    ///   blocked mention clears `pending` and marks route ownership lost (`routeModified = true`).
    public mutating func observeDraftDestination(_ route: GramDraftRoute, text: String) {
        let previous = draftDestination
        let next = DraftDestination(route)
        draftDestination = next

        var mutated = false
        if var send = inFlight, !send.draftModified, text != send.expectedDraft {
            send.draftModified = true
            inFlight = send
            mutated = true
        }

        let routeChanged: Bool
        switch next {
        case .queue:
            switch previous {
            case .agent, .blocked:
                routeChanged = true
            case .queue:
                routeChanged = false
            }
        case .agent(let recipient):
            if let active = activeRecipient {
                routeChanged = recipient.caseInsensitiveCompare(active) != .orderedSame
            } else {
                routeChanged = inFlight != nil || pending != nil || !previous.matches(next)
            }
        case .blocked:
            routeChanged = inFlight != nil || pending != nil || !previous.matches(next)
        }

        if routeChanged {
            pending = nil
            if var send = inFlight {
                send.routeModified = true
                inFlight = send
            }
            mutated = true
        }

        if mutated {
            generation &+= 1
        }
    }

    /// The preserved explicit recipient still valid for the current reply parent,
    /// or `nil` if no preserved route applies.
    public func preservedRecipient(forReplyTo replyTo: String?) -> String? {
        guard let pending, pending.replyTo == replyTo else { return nil }
        return pending.to
    }

    /// Records that the owner cancelled or switched `replyingTo` without necessarily editing
    /// the composer draft text.
    ///
    /// Clears any preserved recipient (which was scoped to the previous reply parent) and marks
    /// reply and route ownership lost on an in-flight send so completion never clears the new
    /// reply selection or restores the cancelled route, while keeping sent-text ownership intact
    /// so an already-posted caption that the owner did not edit is still consumed cleanly.
    public mutating func invalidateReply() {
        pending = nil
        if var send = inFlight {
            send.replyModified = true
            send.routeModified = true
            inFlight = send
        }
        generation &+= 1
    }

    /// Records that the owner explicitly cleared the preserved `@recipient` banner without
    /// necessarily editing the composer draft text.
    ///
    /// Clears `pending` and prevents an in-flight retry from restoring the cleared recipient
    /// when it finishes, while preserving sent-text ownership for any already-posted caption
    /// the owner did not edit.
    public mutating func clearPreservedRecipient() {
        pending = nil
        if var send = inFlight {
            send.routeModified = true
            inFlight = send
        }
        generation &+= 1
    }

    /// Full reset: invalidates any preserved or in-flight send state across text, route, and
    /// reply (used on host/store switch, explicit mention picker/pill addressing, or clearing
    /// all staged attachments).
    public mutating func invalidate() {
        pending = nil
        inFlight = nil
        generation &+= 1
    }

    /// Captures an immutable send snapshot (`route`, `generation`) before awaiting a send pass.
    /// Pass `preservePending: false` for text-only sends so they never inherit a preserved
    /// attachment route while still participating in owner-edit tracking.
    public mutating func beginSend(
        explicitDraftTo: String?,
        replyTo: String?,
        text: String,
        preservePending: Bool = true
    ) -> Batch {
        let resolvedExisting = preservePending ? pending : nil
        let preservedTo = (resolvedExisting?.replyTo == replyTo) ? resolvedExisting?.to : nil
        let route = PendingAttachmentRoute.resolve(
            existing: resolvedExisting,
            explicitDraftTo: explicitDraftTo,
            replyTo: replyTo
        )
        let startedFromPreserved = (explicitDraftTo == nil) && (preservedTo != nil)
        if !startedFromPreserved {
            pending = nil
        }
        generation &+= 1
        inFlight = InFlightSend(
            generation: generation,
            route: route,
            startedFromPreserved: startedFromPreserved,
            expectedDraft: text
        )
        draftDestination = explicitDraftTo.map { .agent($0) } ?? .queue
        return Batch(route: route, generation: generation)
    }

    /// Reconciles `pending` and `inFlight` after a send finishes, returning `true` when the
    /// send succeeded without any intervening owner mutation to text, route, or reply (so the
    /// caller may safely clear an active `replyingTo` matching `batch.route.replyTo`).
    ///
    /// On a partial attachment failure (`!succeeded && hasRemainingAttachments`), preserves
    /// `batch.route` only when neither route nor reply ownership was invalidated and either the
    /// send inherited an already-preserved route or programmatically consumed the draft's
    /// explicit `@recipient`.
    @discardableResult
    public mutating func finishSend(
        batch: Batch,
        succeeded: Bool,
        hasRemainingAttachments: Bool,
        clearedDraft: Bool,
        text: String
    ) -> Bool {
        guard var send = inFlight, send.generation == batch.generation else { return false }
        if !send.draftModified && text != send.expectedDraft {
            send.draftModified = true
            generation &+= 1
        }
        inFlight = nil
        if succeeded || !hasRemainingAttachments {
            pending = nil
            return succeeded && !send.draftModified && !send.routeModified && !send.replyModified
        }
        if !send.routeModified, !send.replyModified,
           send.route.to != nil,
           send.startedFromPreserved || (clearedDraft && send.didConsumeDraft) {
            pending = send.route
        } else {
            pending = nil
        }
        return false
    }
}

/// Pure navigation-intent state for jumping from a quoted reply preview to its original
/// message, coordinating search clearing, `renderLimit` widening, and suppressing the
/// search-clear handler's default window reset and scroll-to-newest actions.
public struct GramReplyJumpState: Equatable, Sendable {
    public struct Plan: Equatable, Sendable {
        public let targetID: String
        public let renderLimit: Int
        public let clearsSearch: Bool

        public init(targetID: String, renderLimit: Int, clearsSearch: Bool) {
            self.targetID = targetID
            self.renderLimit = renderLimit
            self.clearsSearch = clearsSearch
        }
    }

    public private(set) var pendingTargetID: String?
    public private(set) var jumpToken: Int = 0
    /// Suppresses `onChange(of: search)` resetting `renderLimit` when search was cleared
    /// specifically to reveal a quoted reply parent.
    public private(set) var suppressNextSearchClearReset: Bool = false
    /// Suppresses `WindowedBottomFeed`'s `.task(id: search)` scrolling back to the newest
    /// message when search was cleared specifically for a quote jump.
    public private(set) var suppressNextSearchClearScroll: Bool = false

    public init() {}

    /// Plans a jump to `targetID`. Returns `nil` when `targetID` is not in either list
    /// (caller should fetch older pages before retrying).
    public mutating func planJump(
        to targetID: String,
        visibleMessageIDs: [String],
        allMessageIDs: [String],
        currentRenderLimit: Int,
        activeSearch: String
    ) -> Plan? {
        if let index = visibleMessageIDs.firstIndex(of: targetID) {
            let nextLimit = max(currentRenderLimit, index + 1)
            pendingTargetID = targetID
            jumpToken += 1
            return Plan(targetID: targetID, renderLimit: nextLimit, clearsSearch: false)
        }
        guard let index = allMessageIDs.firstIndex(of: targetID) else { return nil }
        let clearsSearch = !activeSearch.isEmpty
        if clearsSearch {
            suppressNextSearchClearReset = true
            suppressNextSearchClearScroll = true
        }
        let nextLimit = max(currentRenderLimit, index + 1)
        pendingTargetID = targetID
        jumpToken += 1
        return Plan(targetID: targetID, renderLimit: nextLimit, clearsSearch: clearsSearch)
    }

    /// How a tap on a quoted reply ended (`find`).
    public enum SearchResult: Equatable, Sendable {
        case found(Plan)
        case missed(Miss)
    }

    public enum Miss: Sendable, Equatable {
        case unavailable, notFoundYet, failed
    }

    public enum PageResult: Sendable, Equatable {
        case grew
        /// A page is still loading, was stale, or added no new messages.
        case unchanged
        case failed
    }

    /// Looks for a quoted original: in what is loaded, then in at most `maxPages` older pages.
    /// Nil only when the task was cancelled; every other end is one the reader must see.
    ///
    /// Check the current list after every attempt. A concurrent fetch can supply the
    /// original even if this attempt failed or was refused as stale.
    @MainActor
    public static func find(
        maxPages: Int,
        plan: @MainActor () -> Plan?,
        hasOlder: @MainActor () -> Bool,
        loadOlder: @MainActor () async -> PageResult
    ) async -> SearchResult? {
        var pages = 0
        var lastPage: PageResult?
        while !Task.isCancelled {
            if let plan = plan() { return .found(plan) }
            guard hasOlder() else { return .missed(.unavailable) }
            if lastPage == .failed { return .missed(.failed) }
            guard lastPage != .unchanged, pages < maxPages else { return .missed(.notFoundYet) }
            pages += 1
            lastPage = await loadOlder()
        }
        return nil
    }

    /// Consumes and returns `pendingTargetID` once the scroll task starts so remounting
    /// the feed (e.g. returning from Saved) never replays an already-executed jump.
    public mutating func consumePendingTarget() -> String? {
        defer { pendingTargetID = nil }
        return pendingTargetID
    }

    /// Returns whether `onChange(of: search)` should reset `renderLimit` back to the default
    /// window. Returns `false` once when `newSearch` became empty as part of a quote jump.
    public mutating func shouldResetRenderLimitOnSearchChange(newSearch: String) -> Bool {
        if newSearch.isEmpty && suppressNextSearchClearReset {
            suppressNextSearchClearReset = false
            return false
        }
        suppressNextSearchClearReset = false
        return true
    }

    /// Returns whether the feed's search-change scroll task should scroll to the newest row.
    /// Returns `false` once when `newSearch` became empty as part of a quote jump.
    public mutating func shouldScrollToNewestOnSearchChange(newSearch: String) -> Bool {
        if newSearch.isEmpty && suppressNextSearchClearScroll {
            suppressNextSearchClearScroll = false
            return false
        }
        suppressNextSearchClearScroll = false
        return true
    }

    /// Clears any unconsumed jump target and search-clear suppression (e.g. switching to
    /// Saved, backgrounding, or switching connections).
    public mutating func clearPending() {
        pendingTargetID = nil
        suppressNextSearchClearReset = false
        suppressNextSearchClearScroll = false
    }
}

/// `gram.list` result. `messages` is OPTIONAL because a conditional fetch that still
/// matches answers `type: "gram_list_unchanged"`, which carries no messages at all —
/// and because a daemon predating the digest sends neither `digest` nor that variant,
/// in which case this decodes exactly as it always did.
struct GramListResult: Decodable {
    let messages: [GramMessage]?
    let digest: String?
    let storeID: String?
    /// Paging, absent on a daemon that predates it — which is exactly the same shape
    /// as "this answer is the whole list".
    let hasMore: Bool?
    let unreadCount: Int?

    enum CodingKeys: String, CodingKey {
        case messages
        case digest
        case storeID = "store_id"
        case hasMore = "has_more"
        case unreadCount = "unread_count"
    }
}

/// One `gram.list` answer, as the inbox model consumes it.
public struct GramListAnswer: Sendable, Equatable {
    /// The full list, or nil when the daemon said "unchanged" — NOT an empty inbox.
    /// Keeping those two cases distinct is the whole point of the type: collapsing
    /// them would blank the inbox on every successful conditional poll.
    public let messages: [GramMessage]?
    /// Fingerprint to send back as `ifUnchangedDigest`; nil on a daemon without it,
    /// which simply means every poll stays unconditional.
    public let digest: String?
    public let storeID: String?
    /// Whether older messages remain beyond this page. Nil on a daemon without paging,
    /// where the answer IS everything, so nil must read as "no more" and never as
    /// "unknown, keep asking".
    public let hasMore: Bool?
    /// Unread agent->owner count over the WHOLE store, not this page. It exists so a
    /// windowed client's badge stays honest; nil on a daemon without paging, where the
    /// client counts the full list it already holds.
    public let unreadCount: Int?

    public init(messages: [GramMessage]?, digest: String?, storeID: String?,
                hasMore: Bool? = nil, unreadCount: Int? = nil) {
        self.messages = messages
        self.digest = digest
        self.storeID = storeID
        self.hasMore = hasMore
        self.unreadCount = unreadCount
    }

    public var isUnchanged: Bool { messages == nil }

    /// The tab badge's count from an `unread_only` answer: the daemon's whole-store
    /// `unreadCount` when it sends one, since a paging daemon's answer holds only a page;
    /// otherwise the messages it returned, which on a daemon without paging are all of
    /// them. Nil when the answer carries neither (unchanged).
    public var unreadBadgeCount: Int? { unreadCount ?? messages?.count }
}

/// `gram.post` / `gram.send` / `gram.grab` result (`type` varies). Only the echoed
/// `message` is decoded — the type discriminator is ignored.
struct GramMessageResult: Decodable {
    let message: GramMessage
}

/// `gram.get_file` result (`type: "gram_file_content"`): the file's bytes inline.
struct GramFileContentResult: Decodable {
    let name: String
    let mime: String
    let size: UInt64
    let dataBase64: String
    enum CodingKeys: String, CodingKey {
        case name, mime, size
        case dataBase64 = "data_base64"
    }
}

/// `gram.get_file_chunk` result (`type: "gram_file_chunk"`): one bounded range of a file.
/// `size` is the whole file's, so a downloader knows when it is done.
struct GramFileChunkResult: Decodable {
    let name: String
    let mime: String
    let size: UInt64
    let offset: UInt64
    let dataBase64: String
    enum CodingKeys: String, CodingKey {
        case name, mime, size, offset
        case dataBase64 = "data_base64"
    }
}
