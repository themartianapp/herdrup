import XCTest

extension XCTestCase {
    /// Device comparisons need the same numeric evidence on passes and skips. No UI strings.
    @nonobjc func attachMeasurements(_ name: String, _ values: [String: Int?]) {
        guard let data = try? JSONEncoder().encode(values) else { return }
        let report = XCTAttachment(string: String(decoding: data, as: UTF8.self))
        report.name = name
        report.lifetime = .keepAlways
        add(report)
    }

    /// Keeps `shot` in the result bundle as `name`, whether the test passes or fails.
    @nonobjc func attach(_ shot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Keeps a screenshot of `app` in the result bundle as `name`.
    @nonobjc func attach(_ app: XCUIApplication, _ name: String) {
        attach(app.screenshot(), name)
    }
}
