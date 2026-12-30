import XCTest

/// Whether `condition` holds within `timeout`, checked every `interval` seconds.
///
/// JUDGES EVERY READ IT STARTS, INCLUDING ONE MORE AFTER THE DEADLINE. One accessibility
/// query can take seconds on a slow runner, and a waiter that gives up at its deadline
/// while that read is still in flight (as `XCTNSPredicateExpectation` does) fails on a
/// state that already matched. This is the GramTests `waitForPredicate` pattern (#440).
/// An `interval` of 0 re-checks without sleeping.
func poll(_ timeout: TimeInterval, every interval: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if condition() { return true }
        if interval > 0 { Thread.sleep(forTimeInterval: interval) }
    } while Date() < deadline
    return condition()
}

/// The value `sample` reads once it has held still: `matches` consecutive comparisons, each
/// between two reads at least `interval` apart, found it equal (and `accept` true). `stable`
/// is false when `timeout` passed first; `value` is then the last read, for the message.
///
/// EVERY COMPARISON SPANS A REAL INTERVAL. Two reads taken back to back agree while a change
/// is still on its way: a DEBUG counter that publishes every 250 ms reads the same twice
/// before pending renders land, a decelerating frame reads the same twice within one
/// accessibility snapshot. So the first read is followed by a sleep, never compared at once.
/// Pick `interval` at least the probe's publish period (≥ 0.3 s for the render counters);
/// for frames, equal reads spanning ≥ 0.25 s (`matches: 2` at 0.15 s, or one match at 0.25 s
/// where each read is a slow query). Like `poll`, it judges a read started before the deadline.
func waitForStable<Value: Equatable>(timeout: TimeInterval, interval: TimeInterval, matches: Int = 1,
                                     accept: (Value) -> Bool = { _ in true },
                                     _ sample: () -> Value) -> (value: Value, stable: Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    var last = sample()
    var agreed = 0
    while true {
        Thread.sleep(forTimeInterval: interval)
        let now = sample()
        agreed = now == last && accept(now) ? agreed + 1 : 0
        last = now
        if agreed >= matches { return (now, true) }
        if Date() >= deadline { return (now, false) }
    }
}

/// Gram and Chat publish cumulative row (label) and page (value) counts every 250 ms.
/// A missing number is not a count: subtracting a sentinel can invent a regression
/// or let a negative delta pass an upper bound.
struct RowRenderProbe {
    private let element: XCUIElement
    private let id: String

    init(_ app: XCUIApplication, _ id: String) {
        self.id = id
        element = app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// The feed has already drawn. Two positive readings must agree across publish ticks.
    func settledRows(ready: () -> Bool = { true }) throws -> Int {
        let start = waitForStable(timeout: 10, interval: 0.6, accept: { (label: String) in
            (Int(label) ?? 0) > 0 && ready()
        }) {
            element.exists ? element.label : ""
        }
        return try XCTUnwrap(start.stable ? Int(start.value) : nil,
                             "\(id) did not settle on a positive count; last label: '\(start.value)'")
    }

    func rows(since start: Int) throws -> Int {
        try delta("rows", since: start) { element.label }
    }

    func pages(since start: Int = 0) throws -> Int {
        try delta("pages", since: start) { element.value as? String ?? "" }
    }

    private func delta(_ counter: String, since start: Int, read: () -> String) throws -> Int {
        var raw = ""
        let valid = poll(5, every: 0.3) {
            raw = element.exists ? read() : ""
            return (Int(raw) ?? 0) > 0
        }
        let end = try XCTUnwrap(valid ? Int(raw) : nil,
                                "\(id) \(counter) unreadable after \(start); last reading: '\(raw)'")
        print("\(id) \(counter): \(start) -> \(end)")
        XCTAssertGreaterThanOrEqual(end, start, "\(id) \(counter) went backwards")
        return end - start
    }
}

extension XCTestCase {
    /// Polls the label of the element identified `id` until `condition` holds, and returns
    /// it. Otherwise FAILS THE TEST with the last label read, so the failure shows what the
    /// app actually said.
    @discardableResult
    func pollLabel(_ app: XCUIApplication, _ id: String, _ what: String, timeout: TimeInterval = 10,
                   file: StaticString = #filePath, line: UInt = #line,
                   _ condition: (String) -> Bool) -> String {
        let element = app.descendants(matching: .any).matching(identifier: id).firstMatch
        var last = ""
        let met = poll(timeout, every: 0.3) {
            guard element.exists else { return false }
            last = element.label
            return condition(last)
        }
        if !met { XCTFail("\(what): \(id) = \(last)", file: file, line: line) }
        return last
    }
}

/// `waitForExistence(timeout:)` and `waitForNonExistence(timeout:)` without their blind first
/// second. XCTest's waiter first checks ONE SECOND after the call, so every wait cost at least a
/// second even for an element already on screen: #694's iphone-terminal shard spent 498 s in 480
/// such waits. These check at once, then every 0.2 s, and judge a read still in flight at the
/// deadline (`poll`). Same condition, same timeout.
extension XCUIElement {
    func exists(within timeout: TimeInterval) -> Bool {
        poll(timeout, every: 0.2) { exists }
    }

    func gone(within timeout: TimeInterval) -> Bool {
        poll(timeout, every: 0.2) { !exists }
    }

    /// Opens a group row ("Idle") of the agent list. One idle agent alone is already shown open.
    func tapToExpand() {
        if value as? String != "expanded" { tap() }
    }
}

/// Hittability under a continuously re-sorting roster is a state to WAIT for, not to
/// sample. XCTest has `waitForExistence` but no hittable equivalent, so these poll it
/// the same way — bounded, and failing by returning false so the caller's message,
/// which names the bound, is the one that shows up.
///
/// THEY POLL HITTABILITY, NOT EXISTENCE, and the distinction is the whole point.
/// Existence is satisfied by an element that is in the hierarchy but scrolled
/// off-screen or occluded — precisely the state the original assertion was written to
/// rule out. A bounded wait on existence would be green against a roster that never
/// becomes reachable at all.
///
/// AN ELEMENT WITH NO ON-SCREEN FRAME IS NOT YET HITTABLE, NOT AN ERROR. Asked about an
/// element that exists but whose frame is empty or lies wholly off the screen,
/// `isHittable` does not answer false: XCTest records "Failed to determine hittability …
/// Activation point invalid and no suggested hit points based on element frame" and the
/// test stops. DesktopGramReferenceShots.testGramMixedLatestReference hit that on
/// ipad-script (j_e583ccf1 on iPad 11, j_f6303b1f on iPad Pro). In j_e583ccf1 it asked about
/// "1 unread" 0.86 s after opening Gram and failed; earlier in the same job, on iPad Pro 13,
/// it asked 1.24 s after and the element was hittable at once. So these check the frame
/// first (a frame read of an existing element never raises) and ask for hittability only
/// once the element has a hit point to give.
///
/// THE BOUND IS THE APP'S FRAME AND SPRINGBOARD'S FRAME TOGETHER; neither alone is right:
///   - `XCUIApplication().frame` alone: in an iPad window shrunk out of full screen it did not
///     contain the app's own Back button. SettingsTests.testCompactSettingsSurviveResizeAndResume,
///     window {{329, 359}, {375, 543}}, waited 5 s on a Back button XCTest had found every 0.1 s
///     (j_e5656147), where main's plain `isHittable` passed.
///   - SpringBoard's frame alone: on the desktop-reference iPads it did not contain the Gram
///     feed's bubbles. waitForHittable on "gram-bubble-gr-owner" timed out in 9 of the 22
///     DesktopGramReferenceShots on both iPads (j_111f7dbf), all of which passed with the
///     app's frame (j_e5656147). SpringBoard's frame is likely in another orientation's
///     coordinates there.
/// Each case passed under one of the two, so an element counts as on screen when it overlaps
/// either. Wholly outside both, it has no hit point, and `isHittable` is not asked.
extension XCUIElement {

    func waitForHittable(timeout: TimeInterval) -> Bool {
        let bounds = Self.screenBounds
        return poll(timeout, every: 0.1) { hasFrame(within: bounds) && isHittable }
    }

    func waitForNotHittable(timeout: TimeInterval) -> Bool {
        let bounds = Self.screenBounds
        return poll(timeout, every: 0.1) { !hasFrame(within: bounds) || !isHittable }
    }

    /// `isHittable` without its raise: an element with no on-screen frame is not hittable. Use
    /// it to pick "the hittable one" of several matches. The `resize` fixture's offscreen pane,
    /// which PaneKeepAliveContainer keeps alive, has the same header buttons with no frame, and
    /// asking it `isHittable` stopped TerminalSearchTests.testClosingSearchKeepsThePosition
    /// with "Failed to determine hittability of terminal-find Button: Activation point
    /// invalid" (#1053 iphone-terminal, 2026-12-03 23:55).
    var isHittableOnScreen: Bool { hasFrame(within: Self.screenBounds) && isHittable }

    /// The element's frame, read ONCE, when it exists and that frame is a real rectangle on
    /// screen (the bound above); nil otherwise. No `isHittable`. For an element whose
    /// hittability XCTest misreports: the caller taps this exact frame and checks the outcome
    /// (AgentListChromeTests.testTabletSidebarCanHideAndRestoreInEverySection). Each `frame`
    /// read re-resolves the element, so a separate on-screen check followed by a second read
    /// can hand back another state: an infinite frame once made a coordinate tap raise
    /// "point.x != INFINITY" (j_87f75816).
    var frameOnScreen: CGRect? {
        guard exists else { return nil }
        let frame = frame
        guard !frame.isNull, !frame.isInfinite, !frame.isEmpty,
              Self.screenBounds.contains(where: { !frame.intersection($0).isEmpty }) else { return nil }
        return frame
    }

    /// The app's frame and SpringBoard's frame, read once per wait.
    private static var screenBounds: [CGRect] {
        [XCUIApplication().frame,
         XCUIApplication(bundleIdentifier: "com.apple.springboard").frame]
            .filter { !$0.isEmpty }
    }

    /// Exists with a non-empty frame that overlaps at least one of `bounds`.
    private func hasFrame(within bounds: [CGRect]) -> Bool {
        guard exists else { return false }
        let frame = frame
        guard !frame.isNull, !frame.isInfinite, !frame.isEmpty else { return false }
        return bounds.contains { !frame.intersection($0).isEmpty }
    }

    /// iPadOS animates a restored or resized window into place; frames read during that
    /// animation, and taps aimed with them, are wrong. Two reads 0.3 s apart agree, or 6 s.
    func waitForSettledFrame() {
        _ = waitForStable(timeout: 6, interval: 0.3) { frame }
    }
}
