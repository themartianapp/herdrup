import Foundation

/// The Chat's up arrow (`chat-jump-previous-mine`): the owner's previous message above what the
/// reader sees, one further up per tap (owner decision 2026-11-06). It never stops at a guest's
/// prompt, nor, on a host that keeps turn origins, at one herdr marked as someone else's
/// (gitmoot, a script, another agent). Pure, so the choice is tested without a view.
public enum TranscriptPreviousMine {
    public enum Step: Equatable, Sendable {
        /// Scroll to this turn's prompt.
        case jump(turnID: String)
        /// No such turn is loaded above: fetch the next older page and ask again.
        case loadOlder
        /// No such turn above, and no older history: the button hides.
        case none
    }

    /// The turn is one the button stops at: a prompt the owner wrote, with a time (the chat
    /// draws no prompt row without one), and, when `honoursOrigin`, not marked "other". Without
    /// turn origins on the host every owner-authored prompt counts.
    public static func stops(at turn: TranscriptTurn, honoursOrigin: Bool) -> Bool {
        guard turn.startMs > 0, turn.promptAuthor == .owner else { return false }
        return !honoursOrigin || turn.promptOrigin != .other
    }

    /// What a tap does. `turns` are oldest first, as loaded; the search runs from just above
    /// the turn `above` (exclusive) towards the oldest. `above` is the oldest turn whose prompt
    /// is on screen or below it; nil (every drawn prompt is above the screen) or an id no
    /// longer loaded searches every loaded turn. `hasOlder`: the server has older pages.
    public static func step(in turns: [TranscriptTurn], above: String?, hasOlder: Bool,
                            honoursOrigin: Bool) -> Step {
        let end = above.flatMap { id in turns.firstIndex { $0.id == id } } ?? turns.count
        if let turn = turns[..<end].last(where: { stops(at: $0, honoursOrigin: honoursOrigin) }) {
            return .jump(turnID: turn.id)
        }
        return hasOlder ? .loadOlder : .none
    }

    /// The turn the up arrow last scrolled to, and the scroll offset that jump left the chat
    /// at. It stands for "where the reader is" only while the chat is still there: anything
    /// else that moves the chat (a drag, search, Jump to latest, an older page's anchor) leaves
    /// another offset and so retires it, without each mover having to know about it.
    public struct LastJump: Equatable, Sendable {
        public let turnID: String
        /// The offset once the jump's scroll settled; nil while it is still under way, when a
        /// quick second tap must still go one further up.
        public var offset: Double?

        /// How far the chat may drift (layout rounding, a row settling) and still be where
        /// the jump left it.
        public static let tolerance = 4.0

        public init(turnID: String, offset: Double? = nil) {
            self.turnID = turnID
            self.offset = offset
        }

        /// The chat is still where this jump put it (or the jump has not settled yet).
        public func holds(at currentOffset: Double?) -> Bool {
            guard let offset else { return true }
            guard let currentOffset else { return false }
            return abs(currentOffset - offset) <= Self.tolerance
        }
    }

    /// A jump from the moment it is issued until it settles: whether it arrived, needs putting
    /// right, or was taken over by the reader. One is made per jump, before anything moves.
    ///
    /// The glide can stop short. Issued just after an older page's turn was drawn above the
    /// window, it moved the chat 54 pt in one frame and stopped there, with the prompt still
    /// above the screen (CI 42599598427 job 129153499382, 42632930170 job 129282362492, their
    /// screen recordings). So once the chat is still with the prompt's top above the screen,
    /// the prompt is put at the top again (`correct`), at most `maxCorrections` times.
    ///
    /// The reader's input is the authority on takeover: `readerInput()`, called for any drag
    /// and any wheel or trackpad scroll from the moment the jump is issued, retires it, and no
    /// correction follows. Before that, a takeover was inferred only from the offset, which a
    /// wheel scroll that ended before sampling began left looking like a jump at rest, so the
    /// correction scrolled the reader back (review of #649, F1, round 2: wheel input at 360 ms).
    ///
    /// The offset still counts too, once sampling starts after the glide's own time: the jump
    /// moves the chat only by a correction, which lands by the first or second sample after it,
    /// and any other change of offset is someone else's (an input the observer missed) and
    /// retires the jump. A change that comes with a change of content height is layout (rows
    /// above settling their heights) and is waited out, not taken for the reader.
    public struct Settle: Sendable {
        public enum Action: Equatable, Sendable {
            /// Sample again after `sampleInterval`.
            case wait
            /// Put the prompt at the top of the screen again, without a glide, then sample.
            case correct
            /// The jump is done: record this offset as where it left the chat.
            case settled(offset: Double)
            /// Something else moved the chat: stop, and forget the jump.
            case retire
            /// No scroll view to read: stop without recording anything.
            case giveUp
        }

        public static let maxCorrections = 3
        /// Samples in one wait for rest before the offset the chat has is recorded anyway.
        public static let maxSamples = 20
        /// Movement below this between two samples is rest, not motion.
        public static let stillTolerance = 0.5
        public static let sampleInterval: Duration = .milliseconds(50)

        private var previous: (offset: Double, contentHeight: Double?)?
        private var samples = 0
        private var corrections = 0
        /// A correction was issued and has not visibly landed: the next movement is its own,
        /// unless an earlier sample already showed the prompt at the top.
        private var correcting = false
        /// The reader scrolled, dragged or wheeled since the jump was issued.
        public private(set) var takenOver = false

        public init() {}

        /// The reader moved the chat themselves (a drag, a wheel or trackpad scroll), at any
        /// time since the jump was issued: the jump is theirs no longer.
        public mutating func readerInput() {
            takenOver = true
        }

        /// `promptAbove`: the jump's prompt reports its top above the screen.
        public mutating func sample(offset: Double?, contentHeight: Double?, promptAbove: Bool) -> Action {
            if takenOver { return .retire }
            guard let offset else { return .giveUp }
            let last = previous
            previous = (offset, contentHeight)
            samples += 1
            let ownMotion = correcting
            // The prompt shows at the top: whatever the correction did has landed.
            if !promptAbove { correcting = false }
            if let last {
                if abs(offset - last.offset) < Self.stillTolerance {
                    guard promptAbove, corrections < Self.maxCorrections else { return .settled(offset: offset) }
                    corrections += 1
                    correcting = true
                    previous = nil
                    samples = 0
                    return .correct
                }
                if ownMotion {
                    correcting = false
                } else if contentHeight == last.contentHeight {
                    return .retire
                }
            }
            return samples >= Self.maxSamples ? .settled(offset: offset) : .wait
        }
    }

    /// Where a drawn prompt row sits relative to the chat viewport's top edge (`minY` in the
    /// scroll coordinate space). Reported only on bucket crossings so smooth scrolling never
    /// redraws the chat.
    public enum PromptEdge: Equatable, Sendable {
        /// Prompt top is strictly above the viewport top (`minY < aboveThreshold`).
        case above
        /// Prompt top is pinned at the viewport top within layout-rounding tolerance
        /// (`aboveThreshold <= minY <= atTopMaxY`).
        case atTop
        /// Prompt top is strictly below the viewport top (`minY > atTopMaxY`).
        case belowTop

        public static let aboveThreshold: Double = -1
        public static let atTopMaxY: Double = 1

        public static func classify(minY: Double) -> PromptEdge {
            if minY < aboveThreshold { return .above }
            if minY <= atTopMaxY { return .atTop }
            return .belowTop
        }
    }

    /// The first drawn prompt whose top is at or below the viewport top, along with whether it
    /// is already pinned at the viewport top (so `Down` steps strictly after it) or strictly
    /// below the viewport top (so `Down` selects it instead of skipping it).
    public struct ViewportBoundary: Equatable, Sendable {
        public let turnID: String
        public let isAtTop: Bool

        public init(turnID: String, isAtTop: Bool) {
            self.turnID = turnID
            self.isAtTop = isAtTop
        }
    }

    /// The viewport boundary derived from the DRAWN prompt rows, in drawn order, and the edge
    /// each last reported. The boundary is never cached on its own: it is recomputed whenever
    /// the drawn prompt IDs or their order change (a reload that drops a middle prompt, a new
    /// page above, a widened or slid render window) and whenever an edge changes, so it can
    /// never name a prompt that is no longer drawn or skip one that now is.
    public struct BoundaryTracker: Equatable, Sendable {
        public private(set) var drawnPromptIDs: [String] = []
        public private(set) var edges: [String: PromptEdge] = [:]
        public private(set) var boundary: ViewportBoundary?

        public init() {}

        /// The first drawn prompt whose top is at or below the viewport top; prompts above the
        /// top, or not yet reported, are skipped.
        public static func boundary(drawnPromptIDs: [String],
                                    edges: [String: PromptEdge]) -> ViewportBoundary? {
            for turnID in drawnPromptIDs {
                switch edges[turnID] {
                case .atTop: return ViewportBoundary(turnID: turnID, isAtTop: true)
                case .belowTop: return ViewportBoundary(turnID: turnID, isAtTop: false)
                case .above, nil: continue
                }
            }
            return nil
        }

        /// The drawn prompt rows changed (IDs or order): forget edges of prompts no longer
        /// drawn and recompute the boundary.
        public mutating func setDrawnPrompts(_ turnIDs: [String]) {
            guard turnIDs != drawnPromptIDs else { return }
            drawnPromptIDs = turnIDs
            let drawn = Set(turnIDs)
            edges = edges.filter { drawn.contains($0.key) }
            recompute()
        }

        /// A prompt row reported its edge (or `nil` when it stopped reporting one).
        public mutating func report(_ turnID: String, edge: PromptEdge?) {
            guard edges[turnID] != edge else { return }
            edges[turnID] = edge
            recompute()
        }

        private mutating func recompute() {
            boundary = Self.boundary(drawnPromptIDs: drawnPromptIDs, edges: edges)
        }
    }

    /// Unified prompt-navigation anchor distinguishing an explicit retained jump target from
    /// the current viewport boundary after manual scrolling.
    public enum Anchor: Equatable, Sendable {
        /// Retained jump target while the chat is still where that jump left it (or in flight).
        case selected(turnID: String)
        /// Viewport boundary when no retained jump anchor holds: the first prompt at or below top.
        case viewport(ViewportBoundary?)
    }

    /// Resolved Up and Down targets computed from ONE unified `Anchor` so rendering (button
    /// visibility) and activation (Up/Down taps) never disagree.
    public struct NavigationTargets: Equatable, Sendable {
        public let anchor: Anchor
        public let previous: Step
        public let nextTurnID: String?

        public init(anchor: Anchor, previous: Step, nextTurnID: String?) {
            self.anchor = anchor
            self.previous = previous
            self.nextTurnID = nextTurnID
        }
    }

    /// Resolves the active navigation anchor: `.selected(lastJump.turnID)` while `lastJump`
    /// still holds at `offset` (or is still in flight) and exists in `turns`, otherwise
    /// `.viewport(boundary)`.
    public static func anchor(in turns: [TranscriptTurn], boundary: ViewportBoundary?,
                              lastJump: LastJump?, offset: Double?) -> Anchor {
        if let lastJump, lastJump.holds(at: offset),
           turns.contains(where: { $0.id == lastJump.turnID }) {
            return .selected(turnID: lastJump.turnID)
        }
        return .viewport(boundary)
    }

    /// Up target from `anchor`:
    /// - `.selected(id)` -> strictly before `id`.
    /// - `.viewport(boundary)` -> strictly before `boundary.turnID` (or last owner prompt if `nil`).
    public static func previousStep(in turns: [TranscriptTurn], from anchor: Anchor,
                                    hasOlder: Bool, honoursOrigin: Bool) -> Step {
        switch anchor {
        case .selected(let turnID):
            return step(in: turns, above: turnID, hasOlder: hasOlder, honoursOrigin: honoursOrigin)
        case .viewport(let boundary):
            return step(in: turns, above: boundary?.turnID, hasOlder: hasOlder, honoursOrigin: honoursOrigin)
        }
    }

    /// Down target from `anchor`:
    /// - `.selected(id)` -> strictly after `id`.
    /// - `.viewport(nil)` -> `nil` (no prompt at or below the viewport top).
    /// - `.viewport(boundary)` -> if `boundary` is strictly below the viewport top (`!isAtTop`),
    ///   select `boundary` itself (or the first stopping owner prompt at or after it) without
    ///   skipping it; if `boundary` is already pinned at the viewport top (`isAtTop`), step
    ///   strictly after it.
    public static func nextTurnID(in turns: [TranscriptTurn], from anchor: Anchor,
                                  honoursOrigin: Bool) -> String? {
        switch anchor {
        case .selected(let turnID):
            return next(in: turns, after: turnID, honoursOrigin: honoursOrigin)
        case .viewport(nil):
            return nil
        case .viewport(let boundary?):
            if boundary.isAtTop {
                return next(in: turns, after: boundary.turnID, honoursOrigin: honoursOrigin)
            }
            guard let startIndex = turns.firstIndex(where: { $0.id == boundary.turnID }) else {
                return nil
            }
            return turns[startIndex...]
                .first(where: { stops(at: $0, honoursOrigin: honoursOrigin) })?
                .id
        }
    }

    /// One unified calculation for both rendering (Up/Down button visibility) and activation.
    public static func targets(in turns: [TranscriptTurn], boundary: ViewportBoundary?,
                               lastJump: LastJump?, offset: Double?,
                               hasOlder: Bool, honoursOrigin: Bool) -> NavigationTargets {
        let resolved = anchor(in: turns, boundary: boundary, lastJump: lastJump, offset: offset)
        return NavigationTargets(
            anchor: resolved,
            previous: previousStep(in: turns, from: resolved, hasOlder: hasOlder, honoursOrigin: honoursOrigin),
            nextTurnID: nextTurnID(in: turns, from: resolved, honoursOrigin: honoursOrigin)
        )
    }

    /// The `above` a tap passes to `step`: the last jump's turn while the chat is still where
    /// that jump left it (or while the jump is still in flight), otherwise `boundary` (the
    /// oldest prompt currently on screen or below it). A jump the chat has moved away from is
    /// ignored: the reader is wherever the screen says.
    public static func searchStart(in turns: [TranscriptTurn], boundary: String?, lastJump: LastJump?,
                                   offset: Double?) -> String? {
        switch anchor(in: turns, boundary: boundary.map { ViewportBoundary(turnID: $0, isAtTop: true) },
                      lastJump: lastJump, offset: offset) {
        case .selected(let turnID):
            return turnID
        case .viewport(let boundary):
            return boundary?.turnID
        }
    }

    /// Steps forward to the next (newer) owner prompt strictly after `after` in `turns`
    /// (oldest first). Returns `nil` when `after` is nil, not loaded, or already at/past the
    /// newest matching prompt.
    public static func next(in turns: [TranscriptTurn], after: String?,
                            honoursOrigin: Bool) -> String? {
        guard let after,
              let startIndex = turns.firstIndex(where: { $0.id == after }),
              startIndex + 1 < turns.count else {
            return nil
        }
        return turns[(startIndex + 1)...]
            .first(where: { stops(at: $0, honoursOrigin: honoursOrigin) })?
            .id
    }
}
