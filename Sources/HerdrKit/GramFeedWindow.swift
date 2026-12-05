import Foundation

/// Pure window-trimming policy for eager, bottom-pinned Gram feeds (`GramView`, `GramSavedFeed`).
///
/// Each feed draws an eager `VStack` of its newest `renderLimit` rows (see `WindowedBottomFeed`),
/// widening as the reader scrolls up into older history or jumps to an older unread message.
/// Without trimming, `renderLimit` only ever grows across a session, forcing SwiftUI to lay out
/// hundreds of eager rows during relayouts and iOS background app-switcher snapshots under the
/// 10 s `scene-update` / 5 s `process-exit` watchdogs (`0x8BADF00D`).
public enum GramFeedWindow {
    /// While following the bottom (newest messages), the drawn window may grow up to twice
    /// `window` before sliding back to `window` (mirroring `ChatView.followedWindowCap`).
    public static func followedCap(window: Int) -> Int {
        max(1, window) * 2
    }

    /// Returns the new `renderLimit` when the reader is at (or returns to) the bottom.
    ///
    /// Slides back to `window` once `current` exceeds `followedCap(window:)` while `atBottom`
    /// and not searching; otherwise preserves `current` so scrolling up into older history or
    /// inspecting search matches never discards rows under the reader.
    public static func trimmedLimit(
        current: Int,
        window: Int,
        atBottom: Bool,
        isSearching: Bool
    ) -> Int {
        let base = max(1, window)
        guard atBottom, !isSearching, current > followedCap(window: base) else {
            return current
        }
        return base
    }

    /// Returns the new `renderLimit` when the feed goes off-screen (scene backgrounded or tab
    /// inactive).
    ///
    /// Resets back to `window` when `current > window` and no search is active so returning to
    /// the foreground or back to the Gram tab never remounts hundreds of eager rows at once.
    public static func backgroundLimit(
        current: Int,
        window: Int,
        isSearching: Bool
    ) -> Int {
        let base = max(1, window)
        guard !isSearching, current > base else {
            return current
        }
        return base
    }
}
