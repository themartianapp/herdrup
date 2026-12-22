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
