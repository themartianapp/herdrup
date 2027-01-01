import XCTest

extension XCUIApplication {
    /// The menu button identified `identifier`, or labelled `label`.
    ///
    /// ON iOS 27 A BUTTON INSIDE A MENU `Section` LOSES ITS ACCESSIBILITY IDENTIFIER. Run
    /// 40728450580 (Xcode 27.1, iOS 27.0 simulator) had the ⋯ menu open and listed
    /// `Button, label: 'Increase'` under "Text size" with no `terminal-font-increase` or
    /// `guest-font-increase`, while the same menu's top-level entries (`terminal-share`,
    /// `agent-avatar-edit`) kept theirs; on iOS 26 the identifier was there. The label is the
    /// entry's visible title, so it names the same entry.
    func menuEntry(_ identifier: String, label: String) -> XCUIElement {
        buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", identifier, label)).firstMatch
    }

    /// Scrolls the open menu the way a person does, with drags inside it, until the entry
    /// identified `identifier` can be tapped. At the largest text size the agent page's ⋯ menu is
    /// longer than the screen. XCTest's own scrolling in `tap()` is an accessibility action, so
    /// it does not show that a finger gets there.
    func scrollMenu(to identifier: String, maxDrags: Int = 6) -> Bool {
        let entry = buttons[identifier].firstMatch
        let menu = collectionViews.containing(.button, identifier: identifier).firstMatch
        guard menu.exists(within: 5) else { return false }
        menu.waitForSettledFrame()
        for _ in 0..<maxDrags where !entry.isHittableOnScreen {
            // The list's frame runs on below the menu's visible part (874 pt against 520 on an
            // iPhone 18 Pro), so the drag stays in its upper half.
            let window = frame
            let list = menu.frame.intersection(window)
            guard !list.isEmpty else { return false }
            let origin = coordinate(withNormalizedOffset: .zero)
            func point(_ part: CGFloat) -> XCUICoordinate {
                origin.withOffset(CGVector(dx: list.midX - window.minX,
                                           dy: list.minY + list.height * part - window.minY))
            }
            point(0.45).press(forDuration: 0.05, thenDragTo: point(0.1),
                              withVelocity: .default, thenHoldForDuration: 0.2)
        }
        return entry.isHittableOnScreen
    }
}

/// The container an open menu adds, tracked by count: the app's collection views are counted
/// before the menu opens, and the menu is closed once that count is back. Unlike its items or
/// its opening rectangle, the count does not change while a menu that moves, resizes or swaps
/// its items stays open (iOS 27 presents a menu as one extra collection view, iPhone and iPad).
/// The one way to get one is `open(by:in:)`, which counts before it taps, so the baseline can
/// never be taken with the menu already open.
struct MenuContainer {
    let app: XCUIApplication
    private let before: Int

    private init(_ app: XCUIApplication) {
        self.app = app
        before = app.collectionViews.count
    }

    /// Counts the app's collection views, taps `control` and waits for the menu's container;
    /// nil when no menu opened in `timeout`.
    static func open(by control: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 5) -> MenuContainer? {
        let menu = MenuContainer(app)
        control.tap()
        return poll(timeout, every: 0.2) { app.collectionViews.count > menu.before } ? menu : nil
    }

    func waitForClosed(timeout: TimeInterval = 5) -> Bool {
        poll(timeout, every: 0.2) { app.collectionViews.count == before }
    }
}
