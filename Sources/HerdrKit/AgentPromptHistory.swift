import Foundation

/// One user prompt from a single agent's conversation, shown in the per-agent prompt history
/// popover/sheet inside `ChatView` and tapped to jump straight to that prompt.
public struct AgentPromptHistoryItem: Identifiable, Equatable, Sendable {
    public var id: String { turnID }
    public let turnID: String
    public let excerpt: String
    public let startMs: UInt64
    public let author: TranscriptAuthor
    public let origin: TranscriptOrigin?
    public let replyPreview: String?

    public init(
        turnID: String,
        excerpt: String,
        startMs: UInt64,
        author: TranscriptAuthor = .owner,
        origin: TranscriptOrigin? = nil,
        replyPreview: String? = nil
    ) {
        self.turnID = turnID
        self.excerpt = excerpt
        self.startMs = startMs
        self.author = author
        self.origin = origin
        self.replyPreview = replyPreview
    }

    public static let maxExcerptLength = 160
    public static let maxReplyPreviewLength = 120

    /// Extracts user prompts from an agent's loaded `turns` (oldest first on input), returning
    /// them **newest first** for the per-agent prompt history sheet.
    ///
    /// - Skips promptless turns (e.g. compaction summaries) and turns without a timestamp
    ///   (`startMs == 0`, which `ChatView` never draws a prompt row for).
    /// - When `honoursOrigin` is true, excludes prompts marked `origin == .other` (gitmoot,
    ///   scripts, other agents) so the list reflects human prompts sent to this agent.
    public static func extract(
        from turns: [TranscriptTurn],
        honoursOrigin: Bool = false
    ) -> [AgentPromptHistoryItem] {
        var result: [AgentPromptHistoryItem] = []
        result.reserveCapacity(turns.count)
        for turn in turns.reversed() {
            guard turn.startMs > 0, let author = turn.promptAuthor else { continue }
            if honoursOrigin, turn.promptOrigin == .other { continue }
            guard let excerpt = promptExcerpt(for: turn) else { continue }
            result.append(AgentPromptHistoryItem(
                turnID: turn.id,
                excerpt: excerpt,
                startMs: turn.startMs,
                author: author,
                origin: turn.promptOrigin,
                replyPreview: replyExcerpt(for: turn)
            ))
        }
        return result
    }

    /// Compact relative age string (`"now"`, `"5m"`, `"2h"`, `"3d"`), or `""` when `unixMs == 0`.
    public static func shortAge(fromUnixMs unixMs: UInt64, nowMs: UInt64) -> String {
        guard unixMs > 0 else { return "" }
        let elapsedSeconds = nowMs > unixMs ? Int((nowMs - unixMs) / 1_000) : 0
        if elapsedSeconds < 60 { return "now" }
        let minutes = elapsedSeconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        return "\(days)d"
    }

    private static func promptExcerpt(for turn: TranscriptTurn) -> String? {
        if let parsed = turn.attachmentPrompt {
            let caption = compactSingleLine(parsed.caption, maxLength: maxExcerptLength)
            if !caption.isEmpty { return caption }
            if parsed.files.count == 1, let file = parsed.files.first {
                let name = compactSingleLine(file.name, maxLength: maxExcerptLength)
                if !name.isEmpty { return name }
                return file.isImage ? "Photo" : "Attachment"
            }
            if parsed.files.count > 1 {
                return "\(parsed.files.count) attachments"
            }
        }
        guard let raw = turn.promptText else { return nil }
        let cleaned = compactSingleLine(raw, maxLength: maxExcerptLength)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func replyExcerpt(for turn: TranscriptTurn) -> String? {
        for item in turn.items.reversed() {
            if case .reply(_, let text, _) = item {
                let cleaned = compactSingleLine(text, maxLength: maxReplyPreviewLength)
                if !cleaned.isEmpty { return cleaned }
            }
        }
        return nil
    }

    private static func compactSingleLine(_ text: String, maxLength: Int) -> String {
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }
}

/// Pure jump planner for navigating to a prompt in `ChatView` (via upper/lower prompt arrows
/// or tapping an entry in the per-agent prompt history).
///
/// Solves two root causes of slow/buggy prompt jumping:
/// 1. When the target row lies above `currentDrawnStart`, widens `drawWindow` directly in **one**
///    step to include the target plus `topContextPadding` rows above it (so `topSentinel` does
///    not sit directly against the top edge and fire a competing `showOlder` / `restoreOlderWindow`).
/// 2. Disables sluggish animated `withAnimation { proxy.scrollTo(...) }` glides whenever the jump
///    widens the window, crosses more than `animatedJumpRowThreshold` rows, or Reduce Motion is on,
///    so far jumps land immediately instead of dragging across dozens of rows or stopping short.
public struct ChatPromptJumpPlan: Equatable, Sendable {
    /// Extra rows included above the target when widening the render window in one step,
    /// keeping `topSentinel` clear of the viewport top when earlier rows exist.
    public static let topContextPadding: Int = 2
    /// Maximum row distance for an animated in-window glide; farther jumps snap immediately.
    public static let animatedJumpRowThreshold: Int = 12
    /// Wait before verifying jump arrival: 2 frames for instant jumps, 320 ms for short glides.
    public static let instantSettleDelayMs: UInt64 = 32
    public static let animatedSettleDelayMs: UInt64 = 320

    public let targetRowIndex: Int
    public let targetRowID: String
    public let needsWindowWidening: Bool
    public let windowStartIndex: Int
    public let shouldAnimate: Bool

    public var settleInitialDelayMs: UInt64 {
        shouldAnimate ? Self.animatedSettleDelayMs : Self.instantSettleDelayMs
    }

    public init(
        targetRowIndex: Int,
        targetRowID: String,
        needsWindowWidening: Bool,
        windowStartIndex: Int,
        shouldAnimate: Bool
    ) {
        self.targetRowIndex = targetRowIndex
        self.targetRowID = targetRowID
        self.needsWindowWidening = needsWindowWidening
        self.windowStartIndex = windowStartIndex
        self.shouldAnimate = shouldAnimate
    }

    /// Computes the jump plan for `targetRowIndex`, or `nil` when out of bounds.
    public static func plan(
        targetRowIndex: Int,
        targetRowID: String,
        currentDrawnStart: Int,
        currentAnchorIndex: Int?,
        totalRows: Int,
        reduceMotion: Bool
    ) -> ChatPromptJumpPlan? {
        guard totalRows > 0, targetRowIndex >= 0, targetRowIndex < totalRows else { return nil }
        let clampedDrawnStart = min(max(currentDrawnStart, 0), totalRows - 1)
        let needsWindowWidening = targetRowIndex < clampedDrawnStart
        let windowStartIndex = needsWindowWidening
            ? max(0, targetRowIndex - Self.topContextPadding)
            : clampedDrawnStart
        let isShortInWindowJump: Bool
        if let anchor = currentAnchorIndex, !needsWindowWidening {
            isShortInWindowJump = abs(targetRowIndex - anchor) <= Self.animatedJumpRowThreshold
        } else {
            isShortInWindowJump = false
        }
        let shouldAnimate = !reduceMotion && isShortInWindowJump
        return ChatPromptJumpPlan(
            targetRowIndex: targetRowIndex,
            targetRowID: targetRowID,
            needsWindowWidening: needsWindowWidening,
            windowStartIndex: windowStartIndex,
            shouldAnimate: shouldAnimate
        )
    }
}

/// Pure coordination state for an active prompt jump in `ChatView`.
///
/// While a jump is widening the render window, scrolling, and settling, this coordinator
/// suppresses competing scroll-to-bottom mechanics (`followingLatest` re-engagement on deceleration
/// end, display-link tail-follow `jumpToLatest`, `slideWindowToTail`) and competing top-sentinel
/// `showOlder` reveals so nothing fights or snaps back the jump.
public struct ChatPromptJumpCoordinator: Equatable, Sendable {
    public private(set) var generation: Int = 0
    public private(set) var activeTurnID: String? = nil
    public private(set) var isJumping: Bool = false

    public init() {}

    /// True while a jump is widening, scrolling, or settling: suppresses tail-follow snapback.
    public var suppressesTailFollow: Bool { isJumping }

    /// True while a jump is widening, scrolling, or settling: suppresses top-sentinel `showOlder`.
    public var suppressesTopSentinelPaging: Bool { isJumping }

    /// Starts a new jump to `turnID`, superseding any prior jump, and returns its generation token.
    @discardableResult
    public mutating func beginJump(to turnID: String) -> Int {
        generation += 1
        activeTurnID = turnID
        isJumping = true
        return generation
    }

    /// True when `turnID` and `generation` match the currently tracked jump.
    public func isCurrent(turnID: String, generation: Int) -> Bool {
        self.generation == generation && activeTurnID == turnID
    }

    /// Marks the jump for `generation` finished settling (no-op if superseded or cancelled).
    public mutating func completeJump(generation: Int) {
        guard self.generation == generation else { return }
        isJumping = false
    }

    /// Cancels any active jump (on reader drag/wheel, Find open, Jump to latest, or form submit).
    public mutating func cancel() {
        generation += 1
        activeTurnID = nil
        isJumping = false
    }

    /// Whether the display-link observer may auto-scroll to the tail (`jumpToLatest`/`glideToLatest`).
    public func allowsAutoTailFollow(
        loaded: Bool,
        followingLatest: Bool,
        finding: Bool,
        userInteracting: Bool,
        hasPendingJump: Bool
    ) -> Bool {
        guard !suppressesTailFollow, !hasPendingJump else { return false }
        return loaded && followingLatest && !finding && !userInteracting
    }

    /// Whether deceleration ending may re-engage `followingLatest` when `isAtBottom` is true.
    public func allowsDecelerationTailReengage(
        isAtBottom: Bool,
        finding: Bool,
        hasPendingJump: Bool
    ) -> Bool {
        guard !suppressesTailFollow, !hasPendingJump else { return false }
        return isAtBottom && !finding
    }

    /// Whether `slideWindowToTail()` may trim rows above the tail window.
    public func allowsWindowSlideToTail(
        landed: Bool,
        followingLatest: Bool,
        finding: Bool,
        sendIsLanding: Bool,
        hasPendingJump: Bool
    ) -> Bool {
        guard !suppressesTailFollow, !hasPendingJump else { return false }
        return landed && followingLatest && !finding && !sendIsLanding
    }
}
