import Foundation

/// Who puts the chat back in its place after older rows were drawn above it, and how.
///
/// The rows are drawn first and the place is put back a moment later. In between the chat stands
/// at the top of the new rows, so nothing else may draw rows then: it would take that wrong place
/// for the reader's. One restore owns the chat until it is released. A reader who moves the chat
/// meanwhile keeps it alive (their input starts a new navigation, which it follows); a jump, a
/// search or a cancel ends it, since those go to a place of their own.
public struct OlderRowsRestore: Sendable {
    /// What to do once the chat is back in its place.
    public enum FollowUp: Int, Comparable, Sendable {
        case none = 0
        case revealOnly = 1
        case fetchAllowed = 2
        case retryFetch = 3

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public enum Placement: Equatable, Sendable {
        /// The chat stood still: scroll the row that was on top back to the top.
        case anchor
        /// The reader is moving the chat: shift it by the height that was added. A finger or a
        /// flick carries a scroll to a row away, and leaves the chat a whole window too high.
        case shift
    }

    private var navigation: Int?
    private var claims = 0
    private var readerMoved = false
    private var followUp: FollowUp = .none

    public init() {}

    /// Whether a restore owns the chat in this navigation.
    public func isActive(navigation current: Int) -> Bool { navigation == current }

    /// Starts a restore for `requested` and returns its claim, or nil when that navigation is over
    /// or a restore already runs, which then looks for more rows once it is done.
    public mutating func claim(for requested: Int, navigation current: Int, followUp initial: FollowUp) -> Int? {
        guard requested == current else { return nil }
        if navigation == current {
            followUp = max(followUp, max(.revealOnly, initial))
            return nil
        }
        navigation = current
        claims += 1
        readerMoved = false
        followUp = initial
        return claims
    }

    /// The reader moved the chat, which took it from navigation `old` to `new` (often the same).
    public mutating func readerInput(from old: Int, to new: Int) {
        guard navigation == old else { return }
        navigation = new
        readerMoved = true
    }

    /// How `claim` puts the chat back now, or nil when it lost the chat.
    public func placement(for claim: Int, navigation current: Int) -> Placement? {
        guard claim == claims, navigation == current else { return nil }
        return readerMoved ? .shift : .anchor
    }

    /// A fetch asked for while a restore runs waits for its release.
    public mutating func deferFetch(navigation current: Int, retry: Bool) {
        guard navigation == current else { return }
        followUp = max(followUp, retry ? .retryFetch : .fetchAllowed)
    }

    public var hasFollowUp: Bool { followUp != .none }

    /// Ends `claim` and returns what it left to do.
    public mutating func release(_ claim: Int, navigation current: Int) -> FollowUp {
        guard placement(for: claim, navigation: current) != nil else { return .none }
        defer { cancel() }
        return followUp
    }

    public mutating func cancel() {
        navigation = nil
        followUp = .none
    }
}
