import Foundation
import XCTest
@testable import HerdrKit

final class ChatChartTests: XCTestCase {
    // MARK: - Conformance suite (design/chat-visuals/cases.json)

    private struct CasesFile: Decodable {
        let cases: [CaseItem]
    }

    private struct CaseItem: Decodable {
        let name: String
        let markdown: String
        let expect: Expectation
    }

    private struct Expectation: Decodable {
        let kind: String
        let type: String?
        let title: String?
        let unit: String?
        let highlight: String?
        let note: String?
        let labels: [String]?
        let series: [ExpectedSeries]?
    }

    private struct ExpectedSeries: Decodable {
        let name: String
        let values: [ExpectedValue]
    }

    private enum ExpectedValue: Decodable {
        case number(Double)
        case string(String)
        case null

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let n = try? container.decode(Double.self) {
                self = .number(n)
            } else if let s = try? container.decode(String.self) {
                self = .string(s)
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported chart value")
            }
        }
    }

    private func casesURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // HerdrKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("design/chat-visuals/cases.json")
    }

    private func firstChart(in blocks: [ChatMarkdownBlock]) -> ChatChartModel? {
        for block in blocks {
            switch block {
            case .chart(let model):
                return model
            case .callout(_, _, let body), .details(_, let body), .section(_, let body):
                if let found = firstChart(in: body) { return found }
            default:
                continue
            }
        }
        return nil
    }

    func testConformanceCasesFromMasterJSON() throws {
        let data = try Data(contentsOf: casesURL())
        let suite = try JSONDecoder().decode(CasesFile.self, from: data)
        XCTAssertGreaterThanOrEqual(suite.cases.count, 40, "expected full conformance suite")

        for item in suite.cases {
            let blocks = ChatMarkdown.blocks(item.markdown)
            let found = firstChart(in: blocks)

            if item.expect.kind == "table" {
                XCTAssertNil(found, "case \(item.name): expected table fallback, got chart \(String(describing: found?.type))")
                continue
            }

            guard let chart = found else {
                XCTFail("case \(item.name): expected chart, got blocks \(blocks)")
                continue
            }

            XCTAssertEqual(chart.type.rawValue, item.expect.type, "case \(item.name): type")
            XCTAssertEqual(chart.title, item.expect.title, "case \(item.name): title")
            XCTAssertEqual(chart.unit, item.expect.unit, "case \(item.name): unit")
            XCTAssertEqual(chart.highlight, item.expect.highlight, "case \(item.name): highlight")
            XCTAssertEqual(chart.note, item.expect.note, "case \(item.name): note")
            XCTAssertEqual(chart.labels, item.expect.labels ?? [], "case \(item.name): labels")

            let expectedSeries = item.expect.series ?? []
            XCTAssertEqual(chart.series.count, expectedSeries.count, "case \(item.name): series count")
            for (sIdx, expSeries) in expectedSeries.enumerated() where sIdx < chart.series.count {
                let actual = chart.series[sIdx]
                XCTAssertEqual(actual.name, expSeries.name, "case \(item.name): series[\(sIdx)].name")
                XCTAssertEqual(actual.values.count, expSeries.values.count, "case \(item.name): series[\(sIdx)].values.count")
                for (vIdx, expVal) in expSeries.values.enumerated() where vIdx < actual.values.count {
                    switch (expVal, actual.values[vIdx]) {
                    case (.null, .gap):
                        break
                    case (.number(let expectedNum), .number(let actualNum)):
                        XCTAssertEqual(actualNum, expectedNum, accuracy: 1e-9,
                                       "case \(item.name): series[\(sIdx)][\(vIdx)]")
                    case (.string(let expectedDate), .date(let actualDate)):
                        XCTAssertEqual(actualDate, expectedDate,
                                       "case \(item.name): series[\(sIdx)][\(vIdx)]")
                    default:
                        XCTFail("case \(item.name): series[\(sIdx)][\(vIdx)] mismatch: expected \(expVal), got \(actual.values[vIdx])")
                    }
                }
            }
        }
    }

    // MARK: - Layout & Axis Math

    func testAxisScaleZeroFloorAndNarrowLineRule() {
        // Bars always start at 0 even when range is narrow.
        let bars = ChatChartLayoutMath.axisScale(values: [95, 98, 100], mustIncludeZero: true)
        XCTAssertEqual(bars.min, 0)

        // Line starts at 0 when range >= 25% of max.
        let wideLine = ChatChartLayoutMath.axisScale(values: [5.2, 8.0, 12.5], mustIncludeZero: false, allowAboveZeroWhenNarrow: true)
        XCTAssertEqual(wideLine.min, 0)

        // Line may start above 0 when range < 25% of max.
        let narrowLine = ChatChartLayoutMath.axisScale(values: [92, 95, 100], mustIncludeZero: false, allowAboveZeroWhenNarrow: true)
        XCTAssertGreaterThan(narrowLine.min, 0)
        XCTAssertLessThanOrEqual(narrowLine.min, 92)

        // Negative values include 0 and extend below.
        let neg = ChatChartLayoutMath.axisScale(values: [-4.5, 2.1, 8.3], mustIncludeZero: true)
        XCTAssertLessThan(neg.min, 0)
        XCTAssertGreaterThan(neg.max, 0)
        XCTAssertTrue(neg.ticks.contains(0))
    }

    func testLabelThinningAndCollisionResolution() {
        let thinned = ChatChartLayoutMath.thinnedIndices(
            count: 60, availableWidth: 300, minLabelSpacing: 50, pinnedIndex: 59
        )
        XCTAssertTrue(thinned.contains(59))
        XCTAssertLessThanOrEqual(thinned.count, 10)

        let resolved = ChatChartLayoutMath.resolveVerticalCollisions(
            ys: [100, 104, 108], minGap: 24, minY: 20, maxY: 200
        )
        XCTAssertGreaterThanOrEqual(resolved[1] - resolved[0], 23.9)
        XCTAssertGreaterThanOrEqual(resolved[2] - resolved[1], 23.9)
    }

    func testMonotoneCurveProducesFiniteSegments() {
        let pts = [ChartPoint(x: 0, y: 100), ChartPoint(x: 50, y: 80), ChartPoint(x: 100, y: 90), ChartPoint(x: 150, y: 20)]
        let run = ChatChartLayoutMath.monotoneCurve(pts)
        XCTAssertEqual(run?.segments.count, 3)
        for seg in run?.segments ?? [] {
            XCTAssertTrue(seg.c1.x.isFinite && seg.c1.y.isFinite)
            XCTAssertTrue(seg.c2.x.isFinite && seg.c2.y.isFinite)
        }
    }

    // MARK: - stats, steps, tree

    func testStatsStepsAndTreeDirectives() {
        let statsMd = """
        :::stats
        - €12,480 · Sales in December
        - 312 · Orders
        - 4.2s → 1.1s · Page load
        :::
        """
        XCTAssertEqual(ChatMarkdown.blocks(statsMd), [
            .stats(title: nil, items: [
                ChatStatItem(value: "€12,480", before: nil, label: "Sales in December"),
                ChatStatItem(value: "312", before: nil, label: "Orders"),
                ChatStatItem(value: "1.1s", before: "4.2s", label: "Page load"),
            ]),
        ])

        let stepsMd = """
        :::steps Release checklist
        - ✓ Build verified
        - ✗ Smoke test timed out
        - ○ Publish notes
        :::
        """
        XCTAssertEqual(ChatMarkdown.blocks(stepsMd), [
            .steps(title: "Release checklist", items: [
                ChatStepItem(status: .done, text: "Build verified"),
                ChatStepItem(status: .failed, text: "Smoke test timed out"),
                ChatStepItem(status: .pending, text: "Publish notes"),
            ]),
        ])

        let treeMd = """
        :::tree Project layout
        - src/
          - chart.swift
          - layout.swift
        - README.md
        :::
        """
        XCTAssertEqual(ChatMarkdown.blocks(treeMd), [
            .tree(title: "Project layout", items: [
                ChatTreeItem(name: "src/", depth: 0, isDirectory: true),
                ChatTreeItem(name: "chart.swift", depth: 1, isDirectory: false),
                ChatTreeItem(name: "layout.swift", depth: 1, isDirectory: false),
                ChatTreeItem(name: "README.md", depth: 0, isDirectory: false),
            ]),
        ])
    }

    func testReplySpeechStripsChartDirectiveSyntax() {
        let md = """
        :::chart December was your best month
        type: line; unit: thousand euros; highlight: Dec
        | Month | 2026 |
        |---|---:|
        | Dec | 12.5 |
        :::
        """
        let spoken = ReplySpeechPlainText.spoken(fromMarkdown: md)
        XCTAssertTrue(spoken.contains("December was your best month"))
        XCTAssertFalse(spoken.contains(":::"))
        XCTAssertFalse(spoken.contains("type: line"))
    }

    func testBarsSwitchToRankingWhenLabelsDoNotFitAndAllZeroFlag() {
        let longLabels = ChatMarkdown.blocks("""
        :::chart Long bars
        type: bars
        | Product | Sales |
        |---|---:|
        | Handcrafted stoneware ceramic gift box | 120 |
        | Seasonal lavender beeswax candle | 95 |
        | Espresso cup and saucer set | 80 |
        | Handwoven table runner | 60 |
        :::
        """)
        guard let barsChart = firstChart(in: longLabels) else {
            return XCTFail("expected bars chart")
        }
        XCTAssertEqual(barsChart.type, .bars)
        XCTAssertTrue(BarsChartLayout.shouldUseRankingLayout(model: barsChart, width: 320, textScale: 1.0))

        let shortLabels = ChatMarkdown.blocks("""
        :::chart Short bars
        type: bars
        | Day | Orders |
        |---|---:|
        | Mon | 31 |
        | Tue | 28 |
        | Wed | 34 |
        :::
        """)
        guard let shortChart = firstChart(in: shortLabels) else {
            return XCTFail("expected short bars chart")
        }
        XCTAssertFalse(BarsChartLayout.shouldUseRankingLayout(model: shortChart, width: 360, textScale: 1.0))

        let zeros = ChatMarkdown.blocks("""
        :::chart All zeros
        type: bars
        | Day | Errors |
        |---|---:|
        | Mon | 0 |
        | Tue | 0 |
        | Wed | 0 |
        :::
        """)
        guard let zeroChart = firstChart(in: zeros) else {
            return XCTFail("expected zero chart")
        }
        XCTAssertTrue(zeroChart.isAllZero)
        XCTAssertFalse(shortChart.isAllZero)
    }

    func testSmallDecimalsAndHugeValuesNeverTruncateOrTrap() {
        XCTAssertEqual(ChatChartFormatter.number(0.001), "0.001")
        XCTAssertEqual(ChatChartFormatter.number(0.002), "0.002")
        XCTAssertEqual(ChatChartFormatter.number(0.000125), "0.000125")
        XCTAssertEqual(ChatChartFormatter.axisTick(0.001, step: 0.001), "0.001")
        XCTAssertEqual(ChatChartFormatter.axisTick(0.002, step: 0.001), "0.002")
        XCTAssertFalse(ChatChartFormatter.number(1e20).isEmpty)
        XCTAssertFalse(ChatChartFormatter.axisTick(1e20).isEmpty)
        XCTAssertEqual(ChatChartFormatter.number(.nan), "0")
        XCTAssertEqual(ChatChartFormatter.number(.infinity), "0")
        XCTAssertEqual(ChatChartFormatter.axisTick(-.infinity), "0")
    }

    func testAxisScaleHugeNumbersProduceDistinctBoundedTicks() {
        let scale = ChatChartLayoutMath.axisScale(values: [0, 1e20], mustIncludeZero: true)
        XCTAssertGreaterThanOrEqual(scale.ticks.count, 2)
        XCTAssertLessThanOrEqual(scale.ticks.count, 21)
        XCTAssertEqual(Set(scale.ticks).count, scale.ticks.count, "ticks must be distinct")

        let tiny = ChatChartLayoutMath.axisScale(values: [0.001, 0.002, 0.003], mustIncludeZero: true)
        let labels = tiny.ticks.map { ChatChartFormatter.axisTick($0, step: tiny.step) }
        XCTAssertTrue(labels.contains("0.001") || labels.contains("0.002"), "small tick labels preserved: \(labels)")
    }

    func testStackedChartWithNegativeFallsBackToTable() {
        let md = """
        :::chart Stacked negative
        type: stacked
        | Q | A | B |
        |---|---:|---:|
        | Q1 | 10 | -2 |
        | Q2 | 12 | 4 |
        :::
        """
        let blocks = ChatMarkdown.blocks(md)
        XCTAssertNil(firstChart(in: blocks), "stacked chart with negative value must fall back to table")
    }
}
