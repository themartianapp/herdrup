import XCTest
@testable import HerdrKit

final class DynamicIslandGeometryTests: XCTestCase {
    private typealias Geometry = DynamicIslandGeometry

    private func island(_ idiom: Geometry.Idiom = .phone, portrait: Bool = true, top: Double,
                        width: Double) -> Geometry.Rect? {
        Geometry.island(idiom: idiom, isPortrait: portrait, topSafeAreaInset: top, screenWidth: width)
    }

    /// iPhone 14 Pro, 14 Pro Max, 15 Pro, 16 Pro, 16 Pro Max (and 17/18 Pro, same metrics):
    /// the island is 126 × 37 at y 11, centred on the screen.
    func testDynamicIslandPhonesInPortraitHaveTheIsland() {
        for (top, width) in [(59.0, 393.0), (59, 430), (62, 402), (62, 440), (68, 420)] {
            let rect = island(top: top, width: width)
            XCTAssertEqual(rect, Geometry.Rect(x: (width - 126) / 2, y: 11, width: 126, height: 37),
                           "top inset \(top), width \(width)")
        }
    }

    /// Notch phones (X, 12–14, 16e: 44–50 pt) and Home-button phones (SE: 20 pt) have none.
    func testNotchAndHomeButtonPhonesHaveNoIsland() {
        for (top, width) in [(44.0, 375.0), (47, 390), (48, 414), (50, 375), (20, 375), (58.9, 393)] {
            XCTAssertNil(island(top: top, width: width), "top inset \(top), width \(width)")
        }
    }

    /// In landscape the island sits on the side, away from where the pop-up shows.
    func testLandscapeHasNoIsland() {
        XCTAssertNil(island(portrait: false, top: 0, width: 852))
        XCTAssertNil(island(portrait: false, top: 62, width: 874))
    }

    func testPadAndMacHaveNoIsland() {
        XCTAssertNil(island(.pad, top: 24, width: 1024))
        XCTAssertNil(island(.pad, top: 62, width: 820))
        XCTAssertNil(island(.mac, top: 28, width: 1280))
    }

    /// Pixels, as `UIScreen.nativeBounds` gives them. A phone whose card can sit on the status
    /// bar's row must hide it: a bar over the card takes the taps meant for Cancel.
    func testOpenCardLeavesTheStatusBarWhereItNeverCoversIt() {
        for (width, height) in [(750.0, 1334.0), (1080, 1920)] {  // SE, 8 Plus
            XCTAssertFalse(Geometry.openCardHidesStatusBar(idiom: .phone, screenWidth: width, screenHeight: height))
        }
        XCTAssertFalse(Geometry.openCardHidesStatusBar(idiom: .pad, screenWidth: 2064, screenHeight: 2752))
        XCTAssertFalse(Geometry.openCardHidesStatusBar(idiom: .mac, screenWidth: 2560, screenHeight: 1440))
        // 16e (notch), 18 Pro (island), iPhone Duo's outer and inner displays.
        for (width, height) in [(1170.0, 2532.0), (1206, 2622), (1398, 2034), (2007, 2853), (2853, 2007)] {
            XCTAssertTrue(Geometry.openCardHidesStatusBar(idiom: .phone, screenWidth: width, screenHeight: height),
                          "\(width) × \(height)")
        }
    }

    /// On an island phone the pill wraps the island with a 30 pt ear each side and the card spans
    /// the screen less 10 pt each side, capped at 382 and centred, from y 9.
    func testLayoutGrowsOutOfTheIsland() {
        let rect = island(top: 62, width: 402)
        let layout = Geometry.layout(island: rect, screenWidth: 402, topSafeAreaInset: 62,
                                     screenInset: 16, floatingGap: 6)
        XCTAssertTrue(layout.attachedToIsland)
        XCTAssertEqual(layout.compact, Geometry.Rect(x: 108, y: 11, width: 186, height: 37))
        XCTAssertEqual(layout.expandedX, 10)
        XCTAssertEqual(layout.expandedTop, 9)
        XCTAssertEqual(layout.expandedWidth, 382)

        let small = Geometry.layout(island: island(top: 59, width: 393), screenWidth: 393, topSafeAreaInset: 59,
                                    screenInset: 16, floatingGap: 6)
        XCTAssertEqual(small.expandedWidth, 373)
        XCTAssertEqual(small.expandedX, 10)

        let wide = Geometry.layout(island: island(top: 62, width: 440), screenWidth: 440, topSafeAreaInset: 62,
                                   screenInset: 16, floatingGap: 6)
        XCTAssertEqual(wide.expandedWidth, 382)
        XCTAssertEqual(wide.expandedX, 29)
        XCTAssertEqual(wide.compact.midX, 220)
    }

    /// Without an island both shapes float centred under the top safe area.
    func testLayoutFloatsUnderTheSafeAreaWithoutAnIsland() {
        let pad = Geometry.layout(island: nil, screenWidth: 1024, topSafeAreaInset: 24,
                                  screenInset: 16, floatingGap: 6)
        XCTAssertFalse(pad.attachedToIsland)
        XCTAssertEqual(pad.compact, Geometry.Rect(x: 419, y: 30, width: 186, height: 37))
        XCTAssertEqual(pad.expandedTop, 30)
        XCTAssertEqual(pad.expandedWidth, 382)
        XCTAssertEqual(pad.expandedX, 321)

        let se = Geometry.layout(island: nil, screenWidth: 320, topSafeAreaInset: 20,
                                 screenInset: 16, floatingGap: 6)
        XCTAssertEqual(se.expandedWidth, 288)
        XCTAssertEqual(se.expandedX, 16)
        XCTAssertEqual(se.compact.y, 26)
    }
}
