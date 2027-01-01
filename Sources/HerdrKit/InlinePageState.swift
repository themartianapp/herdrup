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
        agentWorkingDirectory: String? = nil
    ) -> Bool {
        guard file.kind == .page else { return false }
        guard !ChatFile.isBlockedSecretOrHiddenPath(file.path, cwd: agentWorkingDirectory) else {
            return false
        }
        return InteractivePagePolicy.splitEntryPath(
            file.path,
            agentWorkingDirectory: agentWorkingDirectory
        ) != nil
    }
}

/// The height an inline page asks for, from what the page measures in its frame.
///
/// One rule: the card gets the height of the page's content. When the page answers that new frame
/// with yet another height, it may have changed by itself (a picture came in), so it gets that one
/// too. When it does so again, it follows its frame (`vh`), and asking for its content's height each
/// time would go on step by step: it gets the height at which it just fits, or rests where it is
/// when none fits.
public struct InlinePageFit: Equatable, Sendable {
    /// One measurement of the page, in points.
    public struct Sample: Equatable, Sendable {
        public let content: Double
        public let width: Double
        public let frame: Double

        public init(content: Double, width: Double, frame: Double) {
            self.content = content
            self.width = width
            self.frame = frame
        }

        /// What `measureScript` returned in a web view `viewWidth` points wide. A page without a
        /// viewport tag is laid out 980 pixels wide and shown smaller, so its pixels are no points.
        public init?(reading: [Double], viewWidth: Double) {
            guard reading.count == 3, reading[1] > 0, viewWidth > 0 else { return nil }
            let scale = abs(viewWidth - reading[1]) <= 1 ? 1 : viewWidth / reading[1]
            self.init(content: reading[0] * scale, width: viewWidth, frame: reading[2] * scale)
        }
    }

    /// The height to ask for; `nil` until the page was measured.
    public private(set) var height: Double?
    /// The content's height in the last reading. More than `height` in a page that follows its frame.
    public var content: Double? { last?.content }

    private var last: Sample?
    /// The page rests in a frame it follows; asking for its content's height would never end.
    private var following = false
    /// The page has answered a new frame with another height before.
    private var answeredBefore = false

    public init() {}

    /// Takes one reading. Returns whether `height` or `content` changed.
    public mutating func take(_ sample: Sample) -> Bool {
        guard sample.content.isFinite, sample.content > 0, sample.frame.isFinite, sample.frame > 0 else { return false }
        let before = (height, content)
        let previous = last
        last = sample
        guard let previous, let asked = height, previous.width == sample.width else {
            height = sample.content
            following = false
            answeredBefore = false
            return before != (height, content)
        }

        let moved = sample.content - previous.content
        let step = sample.frame - previous.frame
        if step == 0 {
            // The page changed by itself: a fold opened, a picture came in.
            if abs(moved) >= 1 { height = following ? asked + moved : sample.content }
            return before != (height, content)
        }

        // The frame has another height: what did the page make of it?
        let share = moved / step
        if abs(moved) < 1 || abs(share) <= 0.05 {
            height = sample.content
            following = false
            answeredBefore = false
            return before != (height, content)
        }
        let again = answeredBefore || following
        answeredBefore = true

        // 100vh plus a margin moves along, and 120vh stays the same multiple of its frame: seen at once.
        let movedAlong = abs(moved - step) <= max(2, abs(step) / 20)
        let isMultiple = abs(sample.content - previous.content * sample.frame / previous.frame) <= 2
        // Taller than its frame in every frame. Below the line through zero it only grew by itself.
        let outgrows = share >= 1 && sample.content >= share * sample.frame
        following = movedAlong || isMultiple || (again && outgrows)
        if following { return before != (height, content) }

        if again, share > 0, share < 1 {
            // A part follows the frame (50vh): the height at which the page just fits.
            height = (sample.frame + (sample.content - sample.frame) / (1 - share)).rounded(.up)
        } else if again, share < 0, sample.content <= sample.frame {
            // Taller in a smaller frame: it keeps the room, or it would go to and fro.
        } else {
            height = sample.content
        }
        return before != (height, content)
    }

    /// Reads `[content, frame width, frame height]` of a page. As long as the content is lower than
    /// the frame, `scrollHeight` is the frame's height, so the content's own edges count then.
    /// Same rule as `contentHeight` in the desktop app's `sandbox/guard.js`.
    public static let measureScript = """
    (() => {
      // The lowest edge inside el, without what a closed fold holds. A fixed part
      // needs room for itself only, wherever it stands.
      const lowest = (el, low) => {
        for (const c of el.children) {
          const style = getComputedStyle(c);
          if (style.display === "none" || (style.display !== "contents" && c.checkVisibility && !c.checkVisibility())) continue;
          const box = c.getBoundingClientRect();
          const fixed = style.position === "fixed";
          low = Math.max(low, fixed ? box.height : box.bottom);
          if (!fixed && style.overflowY === "visible") low = lowest(c, low);
        }
        return low;
      };
      // What the body adds on one side; the margin of its first or last child may fold into its own.
      const edge = (body, side, child) => {
        const style = getComputedStyle(body);
        return parseFloat(style["padding" + side]) + parseFloat(style["border" + side + "Width"]) +
          Math.max(parseFloat(style["margin" + side]), child ? parseFloat(getComputedStyle(child)["margin" + side]) : 0);
      };
      const root = document.documentElement, body = document.body;
      const view = document.scrollingElement || root;
      const frame = view.clientHeight;
      const full = Math.max(root.scrollHeight, body ? body.scrollHeight : 0);
      const sample = (content) => [content, view.clientWidth, frame];
      // One pixel more is rounding, in a page that is shown smaller.
      if (full > frame + 1 || !body) return sample(full);
      let low = root.getBoundingClientRect().height, above = 0;
      if (low >= frame) {
        // The body fills the frame (min-height: 100vh, or no doctype): what is in it counts,
        // without the room left above it where it is centred.
        const range = document.createRange();
        range.selectNodeContents(body);
        const inside = range.getBoundingClientRect();
        const top = edge(body, "Top", body.firstElementChild);
        low = top + inside.height + edge(body, "Bottom", body.lastElementChild);
        above = Math.max(0, inside.top - top);
      }
      if (low < frame) low = Math.max(low, lowest(body, 0) - above);
      return sample(Math.min(frame, Math.ceil(low)));
    })()
    """
}

/// Pure height clamping for inline interactive pages inside a chat reply.
public enum InlinePageLayout {
    public static let minHeight: Double = 40
    /// The least a page may grow to in a low chat; also the height of a notice in its place.
    public static let leastMaxHeight: Double = 180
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
    /// at least `leastMaxHeight`, or `fallbackMaxHeight` when chat height is not yet known).
    public static func maxHeight(forChatHeight chatHeight: Double) -> Double {
        guard chatHeight.isFinite, chatHeight > 0 else { return fallbackMaxHeight }
        let scaled = (chatHeight * maxChatHeightFraction).rounded(.down)
        return max(leastMaxHeight, scaled)
    }

    /// Clamps the height a page asks for between `minHeight` and `maxHeight(forChatHeight:)`.
    /// When the page's content is taller than that, `scrollsInternally` is `true`.
    public static func sizing(for fit: InlinePageFit, chatHeight: Double) -> Sizing {
        let cap = maxHeight(forChatHeight: chatHeight)
        guard let asked = fit.height, let content = fit.content else {
            return Sizing(height: min(defaultHeight, cap), scrollsInternally: false)
        }
        let height = min(max(asked.rounded(.up), minHeight), cap)
        return Sizing(height: height, scrollsInternally: content > height)
    }

    /// Filters out sub-point measurement jitter so the chat layout stays stable.
    public static func heightChangedSignificantly(from oldHeight: Double, to newHeight: Double) -> Bool {
        abs(newHeight - oldHeight) >= 1
    }
}
