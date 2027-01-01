import Foundation

/// Identifies one interactive agent page card inside a specific chat reply.
public struct InlinePageKey: Equatable, Hashable, Sendable {
    public let replyID: String
    public let fileID: String

    public init(replyID: String, fileID: String) {
        self.replyID = replyID
        self.fileID = fileID
    }
}

/// Pure single-active inline page state per chat conversation.
///
/// Nothing runs before the user explicitly asks (`active == nil`), at most one page runs
/// inline per chat (showing another hides the first), and hiding or losing the reply clears it.
public struct InlinePageController: Equatable, Sendable {
    public private(set) var active: InlinePageKey?

    public init(active: InlinePageKey? = nil) {
        self.active = active
    }

    public func isShowing(_ key: InlinePageKey) -> Bool {
        active == key
    }

    /// Returns the active file ID for `replyID`, or `nil` when no inline page runs in that reply.
    public func activeFileID(in replyID: String) -> String? {
        guard let active, active.replyID == replyID else { return nil }
        return active.fileID
    }

    /// Toggles `key`. Returns `true` when `key` is now showing, `false` when hidden.
    /// Starting another page replaces (hides) the previously active one.
    @discardableResult
    public mutating func toggle(_ key: InlinePageKey) -> Bool {
        if active == key {
            active = nil
            return false
        }
        active = key
        return true
    }

    /// Stops any running inline page.
    public mutating func hide() {
        active = nil
    }

    /// Stops the active inline page when its reply is no longer in the visible transcript.
    public mutating func hideIfMissing(validReplyIDs: Set<String>) {
        guard let active, !validReplyIDs.contains(active.replyID) else { return }
        self.active = nil
    }
}

/// Eligibility rules for showing an interactive agent page inline inside a reply.
/// Matches the side panel's access rules so the button never appears where the page cannot open.
public enum InlinePagePolicy {
    public static func canShowInline(
        file: ChatFile,
        canOpenFiles: Bool,
        agentWorkingDirectory: String? = nil
    ) -> Bool {
        guard canOpenFiles, file.kind == .page else { return false }
        guard !ChatFile.isBlockedSecretOrHiddenPath(file.path, cwd: agentWorkingDirectory) else {
            return false
        }
        return InteractivePagePolicy.splitEntryPath(
            file.path,
            agentWorkingDirectory: agentWorkingDirectory
        ) != nil
    }
}

/// Pure height clamping for inline interactive pages inside a chat reply.
public enum InlinePageLayout {
    public static let minHeight: Double = 180
    public static let defaultHeight: Double = 240
    public static let fallbackMaxHeight: Double = 420
    public static let maxChatHeightFraction: Double = 0.6

    public struct Sizing: Equatable, Sendable {
        public let height: Double
        public let scrollsInternally: Bool

        public init(height: Double, scrollsInternally: Bool) {
            self.height = height
            self.scrollsInternally = scrollsInternally
        }
    }

    /// Maximum inline height for a chat viewport height (about 60% of the chat height,
    /// floored at `minHeight`, or `fallbackMaxHeight` when chat height is not yet known).
    public static func maxHeight(forChatHeight chatHeight: Double) -> Double {
        guard chatHeight.isFinite, chatHeight > 0 else { return fallbackMaxHeight }
        let scaled = (chatHeight * maxChatHeightFraction).rounded(.down)
        return max(minHeight, scaled)
    }

    /// Clamps a measured page content height between `minHeight` and `maxHeight(forChatHeight:)`.
    /// When the page's content exceeds the cap, `scrollsInternally` is `true`.
    public static func clampedHeight(contentHeight: Double?, chatHeight: Double) -> Sizing {
        let cap = maxHeight(forChatHeight: chatHeight)
        guard let raw = contentHeight, raw.isFinite, raw > 0 else {
            return Sizing(height: min(defaultHeight, cap), scrollsInternally: false)
        }
        let rounded = raw.rounded(.up)
        let height = min(max(rounded, minHeight), cap)
        return Sizing(height: height, scrollsInternally: raw > cap)
    }

    /// Filters out sub-point measurement jitter so the chat layout stays stable.
    public static func heightChangedSignificantly(from oldHeight: Double, to newHeight: Double) -> Bool {
        abs(newHeight - oldHeight) >= 1
    }
}
