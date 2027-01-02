import XCTest

/// Step 1 (#1547) streaming chart and chart-menu verification checks on iPhone and iPad:
/// - An unfinished (unclosed) `:::chart` block renders as a normal table while streaming
/// - Once the closing `:::` arrives, it switches to the rendered chart once
/// - "Show as table" toggles back to the table and "Show as chart" restores the chart
/// - "Copy table" writes the chart's Markdown table to the clipboard (verified via `chat-copy-probe`)
final class ChatStreamingChartStepChecksTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func copiedText(_ app: XCUIApplication) -> String? {
        let label = app.descendants(matching: .any)["chat-copy-probe"].firstMatch.label
        let json = (try? JSONSerialization.jsonObject(with: Data(label.utf8))) as? [String: Any]
        return json?["copied"] as? String
    }

    func testStreamingChartTransitionsFromTableToChartAndSupportsTableActions() {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let app = XCUIApplication.launched(
            mock: "chatview",
            environment: [
                "HERDR_STEADY_CARET": "1",
                "HERDR_MOCK_STILL": "1",
                "HERDR_MOCK_CHAT_STREAM_CHART": "4",
            ]
        )

        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))

        // 1. While the `:::chart` block is still unclosed, it renders as a normal table, not a chart.
        let streamingTable = app.descendants(matching: .any)["chat-markdown-table"].firstMatch
        XCTAssertTrue(streamingTable.exists(within: 6), "unclosed streaming :::chart must show as a table")
        let lineChart = app.descendants(matching: .any)["chat-chart-line"].firstMatch
        XCTAssertFalse(lineChart.exists, "unclosed :::chart must not render as a chart before closing fence")
        attach(app, "step1-1547-streaming-unclosed-table-\(device)")

        // 2. Once the closing `:::` lands on the next live refresh, it transitions to the chart.
        XCTAssertTrue(lineChart.exists(within: 12), "closed :::chart must transition into the rendered chart")
        XCTAssertFalse(streamingTable.exists, "rendered chart replaces the streaming table")
        attach(app, "step1-1547-streaming-closed-chart-\(device)")

        // 3. Chart menu: "Show as table" and back to "Show as chart".
        let menu = app.buttons["chat-chart-menu-line"].firstMatch
        XCTAssertTrue(menu.exists(within: 5), "chart menu button must exist")
        menu.tap()
        let showAsTable = app.buttons["Show as table"].firstMatch
        XCTAssertTrue(showAsTable.exists(within: 4), "chart menu must offer Show as table")
        showAsTable.tap()

        XCTAssertTrue(streamingTable.exists(within: 4), "Show as table must replace the chart with its table")
        XCTAssertFalse(lineChart.exists)
        attach(app, "step1-1547-show-as-table-\(device)")

        menu.tap()
        let showAsChart = app.buttons["Show as chart"].firstMatch
        XCTAssertTrue(showAsChart.exists(within: 4))
        showAsChart.tap()
        XCTAssertTrue(lineChart.exists(within: 4), "Show as chart must restore the chart")

        // 4. Chart menu: "Copy table" writes the Markdown table to the clipboard.
        menu.tap()
        let copyTable = app.buttons["Copy table"].firstMatch
        XCTAssertTrue(copyTable.exists(within: 4), "chart menu must offer Copy table")
        copyTable.tap()

        let copied = poll(5, every: 0.2) {
            guard let text = self.copiedText(app) else { return false }
            return text.contains("| Week | Sales |") && text.contains("| W4 | 4080 |")
        }
        XCTAssertTrue(
            copied,
            "Copy table must copy the chart's Markdown table (got: \(copiedText(app) ?? "nil"))"
        )
    }
}
