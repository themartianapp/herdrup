import Foundation

/// Where the voice-command island sits: grown out of the Dynamic Island when the device has one,
/// otherwise floating under the top safe area (iPad, Mac, notch and Home-button iPhones, any
/// iPhone in landscape). Points, in the window's coordinates with the origin at its top-left.
public enum DynamicIslandGeometry {
    public enum Idiom: Equatable, Sendable {
        case phone
        case pad
        case mac
    }

    public struct Rect: Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        public var midX: Double { x + width / 2 }
        public var maxY: Double { y + height }
    }

    /// The hardware cut-out on every Dynamic Island iPhone (14 Pro through 18 Pro and Pro Max):
    /// 126 × 37 pt, 11 pt from the top, centred.
    public static let islandWidth: Double = 126
    public static let islandHeight: Double = 37
    public static let islandTop: Double = 11
    /// A portrait top safe-area inset at least this tall means a Dynamic Island: island phones
    /// report 59–68 pt, notch phones 44–50 pt, Home-button phones 20 pt.
    public static let islandMinimumTopInset: Double = 59

    /// The waiting pill: the island widened by an ear on each side (waveform left, timer right),
    /// narrow enough to stay clear of the status bar's clock and icons.
    public static let compactWidth: Double = 186
    /// The expanded card: inset from the screen edges, just above the island so it swallows it.
    public static let expandedMaxWidth: Double = 382
    public static let expandedSideInset: Double = 10
    public static let expandedTop: Double = 9
    public static let expandedCornerRadius: Double = 44

    /// The Dynamic Island's frame, or nil when the device shows none in this orientation.
    public static func island(idiom: Idiom, isPortrait: Bool, topSafeAreaInset: Double,
                              screenWidth: Double) -> Rect? {
        guard idiom == .phone, isPortrait, topSafeAreaInset >= islandMinimumTopInset else { return nil }
        return Rect(x: (screenWidth - islandWidth) / 2, y: islandTop, width: islandWidth, height: islandHeight)
    }

    /// The island's two shapes for one window.
    public struct Layout: Equatable, Sendable {
        /// The waiting pill.
        public let compact: Rect
        /// The expanded card's leading edge, top and width; its height follows its content.
        public let expandedX: Double
        public let expandedTop: Double
        public let expandedWidth: Double
        /// True when the shapes grow out of the hardware island (they sit in the status bar).
        public let attachedToIsland: Bool

        /// Whether the status bar hides while the island shows: only the open card attached to the
        /// hardware island covers the status bar's row, as a system island does. A floating card
        /// sits under the top safe area, which hiding the status bar would shrink (to 0 on an iPad
        /// or a Home-button iPhone), shifting the screen and the card itself while it is open.
        public func hidesStatusBar(expanded: Bool) -> Bool {
            expanded && attachedToIsland
        }
    }

    /// With an `island`, the pill wraps it and the card starts above it. Without one, both float
    /// centred `floatingGap` under the top safe area, the card `screenInset` from each side.
    public static func layout(island: Rect?, screenWidth: Double, topSafeAreaInset: Double,
                              screenInset: Double, floatingGap: Double) -> Layout {
        if let island {
            let width = min(expandedMaxWidth, screenWidth - 2 * expandedSideInset)
            return Layout(
                compact: Rect(x: island.midX - compactWidth / 2, y: island.y, width: compactWidth, height: island.height),
                expandedX: (screenWidth - width) / 2,
                expandedTop: expandedTop,
                expandedWidth: width,
                attachedToIsland: true
            )
        }
        let top = topSafeAreaInset + floatingGap
        let width = min(expandedMaxWidth, screenWidth - 2 * screenInset)
        return Layout(
            compact: Rect(x: (screenWidth - compactWidth) / 2, y: top, width: compactWidth, height: islandHeight),
            expandedX: (screenWidth - width) / 2,
            expandedTop: top,
            expandedWidth: width,
            attachedToIsland: false
        )
    }
}
