import XCTest
import UIKit

/// The regular-width sidebar where it floats over the pane: any portrait window (every
/// portrait iPad, the 13-inch `ipad` shard's 1032 pt too), the unfolded phone and narrow
/// windows (`SidebarSlide.overlays(in:)`, App/SidebarSlide.swift). It comes out by itself only
/// while no agent is open, and goes away when something is chosen in it. So a test that
/// drives the sidebar brings it out first, and one that then drives the pane puts it away
/// first, as a person would. In a wide landscape window the sidebar stands beside the pane:
/// no dim, and these leave it alone.
extension XCUIApplication {
    /// The dim over the pane while the overlay sidebar is out. A tap on it puts the sidebar
    /// away.
    var sidebarScrim: XCUIElement {
        descendants(matching: .any).matching(identifier: "sidebar-scrim").firstMatch
    }

    /// The sidebar toggle labelled `label` ("Show sidebar" in the pane header, "Hide sidebar"
    /// in the panel) that is on screen, if any. A put-away panel keeps its Hide button
    /// offscreen, and the Show button under the dim is hidden from accessibility.
    func sidebarToggle(_ label: String) -> XCUIElement? {
        buttons.matching(NSPredicate(format: "identifier == 'terminal-sidebar-toggle' AND label == %@", label))
            .allElementsBoundByIndex.first { $0.frameOnScreen != nil }
    }

    /// Brings the iPad sidebar out when it is put away behind the pane header's Show button
    /// (floating, or a hidden side-by-side one). Waits up to `timeout` for either toggle, so it
    /// can follow a navigation. Returns whether it tapped Show. Nothing on iPhone.
    @discardableResult
    func showSidebarIfHidden(timeout: TimeInterval = 5,
                             file: StaticString = #filePath, line: UInt = #line) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return false }
        var show: XCUIElement?
        _ = poll(timeout, every: 0.1) {
            show = sidebarToggle("Show sidebar")
            return show != nil || sidebarToggle("Hide sidebar") != nil
        }
        guard let show else { return false }
        show.tap()
        XCTAssertTrue(poll(5, every: 0.1) { self.sidebarToggle("Hide sidebar") != nil },
                      "Show sidebar did not bring the sidebar out", file: file, line: line)
        return true
    }

    /// Puts the floating sidebar away with a tap on the dimmed pane past the panel, as a
    /// person does. Nothing when it is not out, or stands beside the pane.
    func dismissOverlaySidebar(file: StaticString = #filePath, line: UInt = #line) {
        let scrim = sidebarScrim
        guard scrim.exists else { return }
        scrim.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertTrue(scrim.gone(within: 5), "A tap on the dimmed pane did not put the sidebar away",
                      file: file, line: line)
    }

    typealias RosterRenderCounts = (
        publications: Int, rows: Int, avatars: Int, panes: Int,
        home: Int, folders: Int, filters: Int, measured: Int
    )

    /// Parses the DEBUG `roster-render-counters` label (`RosterRenderCounts.summary`) into its
    /// named counters; missing fields default to `-1`.
    func rosterRenderCounts() -> RosterRenderCounts {
        let label = staticTexts["roster-render-counters"].label
        var values: [String: Int] = [:]
        for pair in label.split(separator: " ") {
            let parts = pair.split(separator: "=")
            if parts.count == 2, let value = Int(parts[1]) { values[String(parts[0])] = value }
        }
        return (values["pub"] ?? -1, values["rows"] ?? -1, values["avatars"] ?? -1, values["panes"] ?? -1,
                values["home"] ?? -1, values["folders"] ?? -1, values["filters"] ?? -1, values["measured"] ?? -1)
    }
}
