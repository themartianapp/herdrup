import Foundation

/// Pure-Swift 2D geometry for chart layouts (UIKit/SwiftUI-free so HerdrKit builds on Linux).
public struct ChartPoint: Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct ChartRect: Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var maxX: Double { x + width }
    public var midX: Double { x + width / 2 }
    public var minY: Double { y }
    public var maxY: Double { y + height }
    public var midY: Double { y + height / 2 }
}

/// A cubic Bézier segment from the previous point to `to` with control points `c1`, `c2`.
public struct ChartCubicSegment: Equatable, Hashable, Sendable {
    public let c1: ChartPoint
    public let c2: ChartPoint
    public let to: ChartPoint

    public init(c1: ChartPoint, c2: ChartPoint, to: ChartPoint) {
        self.c1 = c1
        self.c2 = c2
        self.to = to
    }
}

/// A continuous run of points for a line series (split at gaps).
public struct ChartCurveRun: Equatable, Hashable, Sendable {
    public let start: ChartPoint
    public let segments: [ChartCubicSegment]
    public let points: [ChartPoint]

    public init(start: ChartPoint, segments: [ChartCubicSegment], points: [ChartPoint]) {
        self.start = start
        self.segments = segments
        self.points = points
    }
}

/// Pure layout primitives shared across all 9 chart types.
public enum ChatChartLayoutMath {
    /// Fritsch-Carlson monotone cubic spline matching `curve(p)` in `v2.src.html`.
    public static func monotoneCurve(_ points: [ChartPoint]) -> ChartCurveRun? {
        guard let first = points.first else { return nil }
        let n = points.count
        if n == 1 {
            return ChartCurveRun(start: first, segments: [], points: points)
        }
        var d = Array(repeating: 0.0, count: n - 1)
        for i in 0..<(n - 1) {
            let dx = points[i + 1].x - points[i].x
            d[i] = abs(dx) > 1e-9 ? (points[i + 1].y - points[i].y) / dx : 0
        }
        var m = Array(repeating: 0.0, count: n)
        m[0] = d[0]
        m[n - 1] = d[n - 2]
        if n > 2 {
            for i in 1..<(n - 1) {
                if d[i - 1] * d[i] <= 0 {
                    m[i] = 0
                } else {
                    m[i] = 2 * d[i - 1] * d[i] / (d[i - 1] + d[i])
                }
            }
        }
        var segments: [ChartCubicSegment] = []
        segments.reserveCapacity(n - 1)
        for i in 0..<(n - 1) {
            let h = (points[i + 1].x - points[i].x) / 3.0
            let c1 = ChartPoint(x: points[i].x + h, y: points[i].y + m[i] * h)
            let c2 = ChartPoint(x: points[i + 1].x - h, y: points[i + 1].y - m[i + 1] * h)
            segments.append(ChartCubicSegment(c1: c1, c2: c2, to: points[i + 1]))
        }
        return ChartCurveRun(start: first, segments: segments, points: points)
    }

    /// Computes clean axis domain `(min, max, ticks, step)`.
    /// - `mustIncludeZero`: true for bars/stacked/ranking; false for line (which still starts
    ///   at 0 unless `min >= 0` and `(max - min) < 0.25 * max`, per SPEC-charts.md).
    /// - Uses `niceMin + Double(i) * step` with deduplication so huge values never repeat ticks.
    public static func axisScale(
        values: [Double],
        mustIncludeZero: Bool,
        allowAboveZeroWhenNarrow: Bool = false,
        targetTicks: Int = 4
    ) -> (min: Double, max: Double, ticks: [Double], step: Double) {
        let finite = values.filter(\.isFinite)
        guard let rawMin = finite.min(), let rawMax = finite.max() else {
            return (0, 1, [0, 1], 1)
        }
        var lo = rawMin
        var hi = rawMax

        if mustIncludeZero {
            lo = min(0, lo)
            hi = max(0, hi)
        } else if allowAboveZeroWhenNarrow {
            if lo >= 0 {
                let range = hi - lo
                if hi == 0 || range >= 0.25 * hi {
                    lo = 0
                } else {
                    let pad = max(range * 0.15, hi * 0.02)
                    lo = max(0, lo - pad)
                }
            } else if hi <= 0 {
                hi = 0
            }
        }

        if lo == hi {
            if lo == 0 {
                hi = 1
            } else if lo > 0 {
                lo = 0
                let grown = hi * 1.2
                hi = grown.isFinite ? grown : hi
            } else {
                hi = 0
                let grown = lo * 1.2
                lo = grown.isFinite ? grown : lo
            }
        }

        let span = hi - lo
        guard span.isFinite, span > 0 else {
            return (lo, hi, lo == hi ? [lo] : [lo, hi], 1)
        }
        let rawStep = span / Double(max(2, targetTicks - 1))
        let step = niceNumber(rawStep, round: true)
        guard step.isFinite, step > 0 else {
            return (lo, hi, [lo, hi], 1)
        }
        let niceMin = floor(lo / step) * step
        let niceMax = ceil(hi / step) * step
        guard niceMin.isFinite, niceMax.isFinite else {
            return (lo, hi, [lo, hi], step)
        }

        let rawCount = (niceMax - niceMin) / step
        let maxSteps: Int
        if rawCount.isFinite {
            maxSteps = Int(max(1.0, min(20.0, rawCount.rounded())))
        } else {
            maxSteps = 2
        }
        var ticks: [Double] = []
        ticks.reserveCapacity(maxSteps + 1)
        for i in 0...maxSteps {
            let v = niceMin + Double(i) * step
            guard v.isFinite else { break }
            let snapped = abs(v) < step * 1e-9 ? 0.0 : v
            if ticks.last != snapped {
                ticks.append(snapped)
            }
            if snapped >= niceMax - step * 1e-9 { break }
        }
        if ticks.isEmpty {
            ticks = [niceMin, niceMax]
        }
        return (niceMin, niceMax, ticks, step)
    }

    private static func niceNumber(_ range: Double, round: Bool) -> Double {
        guard range.isFinite, range > 0 else { return 1 }
        let exp = floor(log10(range))
        let p = pow(10, exp)
        guard p.isFinite, p > 0 else { return range }
        let frac = range / p
        let niceFrac: Double
        if round {
            if frac < 1.5 { niceFrac = 1 }
            else if frac < 3 { niceFrac = 2 }
            else if frac < 7 { niceFrac = 5 }
            else { niceFrac = 10 }
        } else {
            if frac <= 1 { niceFrac = 1 }
            else if frac <= 2 { niceFrac = 2 }
            else if frac <= 5 { niceFrac = 5 }
            else { niceFrac = 10 }
        }
        let result = niceFrac * p
        return result.isFinite && result > 0 ? result : range
    }

    /// Selects a non-overlapping subset of indices from `0..<count` that fits `availableWidth`
    /// given `minLabelSpacing`. Always keeps `pinnedIndex` (e.g., highlight or last point) if valid.
    public static func thinnedIndices(
        count: Int,
        availableWidth: Double,
        minLabelSpacing: Double,
        pinnedIndex: Int? = nil
    ) -> Set<Int> {
        guard count > 0 else { return [] }
        let rawRatio = availableWidth.isFinite && minLabelSpacing.isFinite ? availableWidth / max(24, minLabelSpacing) : 2.0
        let maxLabels = Int(max(2.0, min(Double(count), floor(rawRatio))))
        if count <= maxLabels {
            return Set(0..<count)
        }
        let step = max(1, Int(ceil(Double(count) / Double(maxLabels))))
        var result: Set<Int> = []
        if let pinned = pinnedIndex, pinned >= 0, pinned < count {
            result.insert(pinned)
            // Anchor stepping backwards from pinned (matches `i % 3 == 2` for 12 months ending at 11).
            var i = pinned - step
            while i >= 0 {
                result.insert(i)
                i -= step
            }
            var j = pinned + step
            while j < count {
                result.insert(j)
                j += step
            }
        } else {
            var i = 0
            while i < count {
                result.insert(i)
                i += step
            }
            if count > 1 {
                // Ensure the last label is shown if it isn't too close to the previous one.
                let lastIncluded = result.max() ?? 0
                if (count - 1 - lastIncluded) * 2 >= step {
                    result.insert(count - 1)
                }
            }
        }
        return result
    }

    /// Separates overlapping vertical label anchors so no two sit closer than `minGap`.
    public static func resolveVerticalCollisions(
        ys: [Double],
        minGap: Double,
        minY: Double,
        maxY: Double
    ) -> [Double] {
        guard ys.count > 1 else { return ys }
        let order = ys.indices.sorted { ys[$0] < ys[$1] }
        var placed = order.map { ys[$0] }

        // Forward pass: push downward.
        for i in 1..<placed.count {
            if placed[i] < placed[i - 1] + minGap {
                placed[i] = placed[i - 1] + minGap
            }
        }
        // Clamp bottom and push upward.
        if let last = placed.last, last > maxY {
            placed[placed.count - 1] = maxY
            for i in stride(from: placed.count - 2, through: 0, by: -1) {
                if placed[i] > placed[i + 1] - minGap {
                    placed[i] = placed[i + 1] - minGap
                }
            }
        }
        // Clamp top.
        if let first = placed.first, first < minY {
            placed[0] = minY
            for i in 1..<placed.count {
                if placed[i] < placed[i - 1] + minGap {
                    placed[i] = placed[i - 1] + minGap
                }
            }
        }

        var result = Array(repeating: 0.0, count: ys.count)
        for (rank, originalIndex) in order.enumerated() {
            result[originalIndex] = placed[rank]
        }
        return result
    }
}

// MARK: - Line chart layout

public struct LineChartLayout: Equatable, Sendable {
    public struct GridLine: Equatable, Sendable {
        public let value: Double
        public let y: Double
        public let label: String
        public let isZero: Bool
    }

    public struct SeriesLayout: Equatable, Sendable {
        public let seriesIndex: Int
        public let name: String
        public let runs: [ChartCurveRun]
        public let points: [ChartPoint?]
        public let endPoint: ChartPoint?
        public let endValueLabel: String?
        public let endLabelY: Double?
        public let isPrimary: Bool
    }

    public struct XLabel: Equatable, Sendable {
        public let index: Int
        public let x: Double
        public let text: String
        public let isHighlighted: Bool
    }

    public let width: Double
    public let height: Double
    public let plotRect: ChartRect
    public let zeroY: Double
    public let gridLines: [GridLine]
    public let series: [SeriesLayout]
    public let xLabels: [XLabel]
    public let xPositions: [Double]

    public static func compute(
        model: ChatChartModel,
        width: Double,
        height: Double,
        textScale: Double = 1.0
    ) -> LineChartLayout {
        let count = model.labels.count
        let rightGutter = min(max(76 * textScale, 68), width * 0.30)
        let leftPad = 2.0
        let topPad = 24.0 * textScale
        let bottomPad = 28.0 * textScale
        let plotW = max(40, width - leftPad - rightGutter)
        let plotH = max(40, height - topPad - bottomPad)
        let plotRect = ChartRect(x: leftPad, y: topPad, width: plotW, height: plotH)

        let allValues = model.series.flatMap { $0.values.compactMap(\.numberValue) }
        let isAllZero = model.isAllZero
        let scale = isAllZero
            ? (min: 0.0, max: 1.0, ticks: [0.0], step: 1.0)
            : ChatChartLayoutMath.axisScale(
                values: allValues,
                mustIncludeZero: false,
                allowAboveZeroWhenNarrow: true,
                targetTicks: 4
            )
        let span = max(1e-9, scale.max - scale.min)
        func yFor(_ v: Double) -> Double {
            if isAllZero { return plotRect.maxY }
            return plotRect.minY + plotRect.height * (1.0 - (v - scale.min) / span)
        }
        let xPositions: [Double] = (0..<count).map { i in
            if count <= 1 { return plotRect.midX }
            return plotRect.minX + plotRect.width * Double(i) / Double(count - 1)
        }

        let zeroY = yFor(max(scale.min, min(scale.max, 0)))

        let gridLines = scale.ticks.map { tick in
            GridLine(
                value: tick,
                y: yFor(tick),
                label: ChatChartFormatter.axisTick(tick, step: scale.step),
                isZero: tick == 0
            )
        }

        let primarySeriesIdx = model.highlightedSeriesIndex ?? 0
        var rawEndYs: [Double] = []
        var endSeriesIndices: [Int] = []
        var tempSeries: [(Int, String, [ChartCurveRun], [ChartPoint?], ChartPoint?, String?, Bool)] = []

        for (sIdx, s) in model.series.enumerated() {
            var pts: [ChartPoint?] = []
            var runs: [ChartCurveRun] = []
            var currentRun: [ChartPoint] = []
            var lastPoint: ChartPoint?
            var lastLabel: String?

            for i in 0..<count {
                if i < s.values.count, let v = s.values[i].numberValue {
                    let pt = ChartPoint(x: xPositions[i], y: yFor(v))
                    pts.append(pt)
                    currentRun.append(pt)
                    lastPoint = pt
                    lastLabel = s.rawValues.indices.contains(i) && !s.rawValues[i].isEmpty
                        ? s.rawValues[i]
                        : ChatChartFormatter.number(v)
                } else {
                    pts.append(nil)
                    if let run = ChatChartLayoutMath.monotoneCurve(currentRun) {
                        runs.append(run)
                    }
                    currentRun = []
                }
            }
            if let run = ChatChartLayoutMath.monotoneCurve(currentRun) {
                runs.append(run)
            }
            if let lp = lastPoint {
                rawEndYs.append(lp.y)
                endSeriesIndices.append(sIdx)
            }
            tempSeries.append((sIdx, s.name, runs, pts, lastPoint, lastLabel, sIdx == primarySeriesIdx))
        }

        let resolvedEndYs = ChatChartLayoutMath.resolveVerticalCollisions(
            ys: rawEndYs,
            minGap: 34.0 * textScale,
            minY: plotRect.minY + 10,
            maxY: plotRect.maxY - 6
        )
        var endYBySeries: [Int: Double] = [:]
        for (i, sIdx) in endSeriesIndices.enumerated() {
            endYBySeries[sIdx] = resolvedEndYs[i]
        }

        let seriesLayouts = tempSeries.map { item in
            SeriesLayout(
                seriesIndex: item.0,
                name: item.1,
                runs: item.2,
                points: item.3,
                endPoint: item.4,
                endValueLabel: item.5,
                endLabelY: endYBySeries[item.0],
                isPrimary: item.6
            )
        }

        let highlightRow = model.highlightedRowIndex
        let avgLabelChars = Double(model.labels.map(\.count).max() ?? 3)
        let minSpacing = max(44.0, (avgLabelChars * 8.5 + 14.0) * textScale)
        let shownX = ChatChartLayoutMath.thinnedIndices(
            count: count,
            availableWidth: plotRect.width,
            minLabelSpacing: minSpacing,
            pinnedIndex: highlightRow ?? (count > 0 ? count - 1 : nil)
        )
        let xLabels = shownX.sorted().map { i in
            XLabel(
                index: i,
                x: xPositions[i],
                text: model.labels[i],
                isHighlighted: i == highlightRow
            )
        }

        return LineChartLayout(
            width: width,
            height: height,
            plotRect: plotRect,
            zeroY: zeroY,
            gridLines: gridLines,
            series: seriesLayouts,
            xLabels: xLabels,
            xPositions: xPositions
        )
    }

    public func nearestIndex(forX x: Double) -> Int? {
        guard !xPositions.isEmpty else { return nil }
        var best = 0
        var bestDist = abs(xPositions[0] - x)
        for i in 1..<xPositions.count {
            let d = abs(xPositions[i] - x)
            if d < bestDist {
                bestDist = d
                best = i
            }
        }
        return best
    }
}

// MARK: - Bars & Stacked layout

public struct BarsChartLayout: Equatable, Sendable {
    public struct BarItem: Equatable, Sendable {
        public let rowIndex: Int
        public let seriesIndex: Int
        public let rect: ChartRect
        public let value: Double
        public let valueLabel: String
        public let isHighlighted: Bool
        public let isNegative: Bool
        public let showValueLabel: Bool
    }

    public struct XLabel: Equatable, Sendable {
        public let index: Int
        public let centerX: Double
        public let text: String
        public let isHighlighted: Bool
    }

    public let width: Double
    public let height: Double
    public let baselineY: Double
    public let bars: [BarItem]
    public let xLabels: [XLabel]
    public let groupCenters: [Double]

    /// SPEC-charts.md: `bars` with one series, no negative values, and at most 12 rows whose
    /// labels cannot ALL be shown in full at the current width (up to two lines each) is drawn
    /// with the `ranking` layout at that width. A layout decision; parsed type stays `.bars`.
    public static func shouldUseRankingLayout(
        model: ChatChartModel,
        width: Double,
        textScale: Double = 1.0
    ) -> Bool {
        guard model.type == .bars,
              model.series.count == 1,
              !model.labels.isEmpty,
              model.labels.count <= 12 else {
            return false
        }
        for val in model.series[0].values {
            if let n = val.numberValue, n < 0 { return false }
        }
        let slotWidth = width / Double(model.labels.count)
        let usableWidth = max(10.0, slotWidth - 6.0)
        let charWidth = 7.4 * textScale
        for label in model.labels {
            if !fitsInTwoLines(label, maxWidth: usableWidth, charWidth: charWidth) {
                return true
            }
        }
        return false
    }

    private static func fitsInTwoLines(_ text: String, maxWidth: Double, charWidth: Double) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if Double(trimmed.count) * charWidth <= maxWidth { return true }
        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 2 else { return false }
        var lineCount = 1
        var currentLen = 0.0
        for word in words {
            let w = Double(word.count) * charWidth
            if w > maxWidth { return false }
            if currentLen == 0 {
                currentLen = w
            } else if currentLen + charWidth + w <= maxWidth {
                currentLen += charWidth + w
            } else {
                lineCount += 1
                if lineCount > 2 { return false }
                currentLen = w
            }
        }
        return true
    }

    public static func compute(
        model: ChatChartModel,
        width: Double,
        height: Double,
        stacked: Bool,
        textScale: Double = 1.0
    ) -> BarsChartLayout {
        let count = model.labels.count
        let seriesCount = model.series.count
        let topPad = 28.0 * textScale
        let bottomPad = 28.0 * textScale
        let plotH = max(40, height - topPad - bottomPad)

        var valuesForScale: [Double] = [0]
        if stacked {
            for r in 0..<count {
                var posSum = 0.0
                var negSum = 0.0
                for s in model.series where r < s.values.count {
                    if let v = s.values[r].numberValue {
                        if v >= 0 { posSum += v } else { negSum += v }
                    }
                }
                valuesForScale.append(posSum)
                valuesForScale.append(negSum)
            }
        } else {
            valuesForScale += model.series.flatMap { $0.values.compactMap(\.numberValue) }
        }

        let allZero = model.isAllZero
        let scale = allZero
            ? (min: 0.0, max: 1.0, ticks: [0.0], step: 1.0)
            : ChatChartLayoutMath.axisScale(values: valuesForScale, mustIncludeZero: true, targetTicks: 4)
        let span = max(1e-9, scale.max - scale.min)
        func yFor(_ v: Double) -> Double {
            if allZero { return topPad + plotH }
            return topPad + plotH * (1.0 - (v - scale.min) / span)
        }
        let baselineY = yFor(0)

        let slotWidth = count > 0 ? width / Double(count) : width
        let groupGap = min(14.0, slotWidth * 0.24)
        let groupWidth = max(4.0, slotWidth - groupGap)
        let highlightRow = model.highlightedRowIndex
        let highlightSeries = model.highlightedSeriesIndex

        var bars: [BarItem] = []
        var groupCenters: [Double] = []
        groupCenters.reserveCapacity(count)

        let showValues = !stacked && seriesCount == 1 && slotWidth >= 28 * textScale

        for r in 0..<count {
            let groupX = Double(r) * slotWidth + groupGap / 2.0
            groupCenters.append(groupX + groupWidth / 2.0)

            if stacked {
                var posBase = 0.0
                var negBase = 0.0
                for (sIdx, s) in model.series.enumerated() {
                    guard r < s.values.count, let v = s.values[r].numberValue, v != 0 else { continue }
                    let y0: Double
                    let y1: Double
                    if v >= 0 {
                        y0 = yFor(posBase + v)
                        y1 = yFor(posBase)
                        posBase += v
                    } else {
                        y0 = yFor(negBase)
                        y1 = yFor(negBase + v)
                        negBase += v
                    }
                    let rect = ChartRect(x: groupX, y: min(y0, y1), width: groupWidth, height: max(1, abs(y1 - y0)))
                    let label = s.rawValues.indices.contains(r) && !s.rawValues[r].isEmpty
                        ? s.rawValues[r] : ChatChartFormatter.number(v)
                    bars.append(BarItem(
                        rowIndex: r, seriesIndex: sIdx, rect: rect, value: v,
                        valueLabel: label, isHighlighted: sIdx == highlightSeries || r == highlightRow,
                        isNegative: v < 0, showValueLabel: false
                    ))
                }
            } else {
                let innerGap = seriesCount > 1 ? min(4.0, groupWidth * 0.08) : 0.0
                let barW = max(3.0, (groupWidth - innerGap * Double(max(0, seriesCount - 1))) / Double(max(1, seriesCount)))
                for (sIdx, s) in model.series.enumerated() {
                    guard r < s.values.count, let v = s.values[r].numberValue else { continue }
                    let bx = groupX + Double(sIdx) * (barW + innerGap)
                    let vy = yFor(v)
                    let top = min(vy, baselineY)
                    let barH = max(2.0, abs(baselineY - vy))
                    let rect = ChartRect(x: bx, y: top, width: barW, height: barH)
                    let label = s.rawValues.indices.contains(r) && !s.rawValues[r].isEmpty
                        ? s.rawValues[r] : ChatChartFormatter.number(v)
                    let isHi = (seriesCount == 1 && r == highlightRow)
                        || (seriesCount > 1 && (sIdx == highlightSeries || r == highlightRow))
                    bars.append(BarItem(
                        rowIndex: r, seriesIndex: sIdx, rect: rect, value: v,
                        valueLabel: label, isHighlighted: isHi,
                        isNegative: v < 0, showValueLabel: showValues
                    ))
                }
            }
        }

        let avgLabelChars = Double(model.labels.map(\.count).max() ?? 3)
        let minSpacing = max(36.0, (avgLabelChars * 8.0 + 10.0) * textScale)
        let allowThinning = count > 12 || model.labels.allSatisfy(ChatChartParser.looksLikeDateOrMonth)
        let shownX: Set<Int> = allowThinning
            ? ChatChartLayoutMath.thinnedIndices(
                count: count,
                availableWidth: width,
                minLabelSpacing: minSpacing,
                pinnedIndex: highlightRow
            )
            : Set(0..<count)
        let xLabels = shownX.sorted().map { i in
            XLabel(index: i, centerX: groupCenters[i], text: model.labels[i], isHighlighted: i == highlightRow)
        }

        return BarsChartLayout(
            width: width,
            height: height,
            baselineY: baselineY,
            bars: bars,
            xLabels: xLabels,
            groupCenters: groupCenters
        )
    }

    public func nearestIndex(forX x: Double) -> Int? {
        guard !groupCenters.isEmpty else { return nil }
        var best = 0
        var bestDist = abs(groupCenters[0] - x)
        for i in 1..<groupCenters.count {
            let d = abs(groupCenters[i] - x)
            if d < bestDist {
                bestDist = d
                best = i
            }
        }
        return best
    }
}

// MARK: - Timeline layout

public struct TimelineChartLayout: Equatable, Sendable {
    public struct WeekTick: Equatable, Sendable {
        public let x: Double
        public let label: String
    }

    public struct RowItem: Equatable, Sendable {
        public let rowIndex: Int
        public let label: String
        public let startX: Double
        public let endX: Double
        public let y: Double
        public let height: Double
        public let isMilestone: Bool
        public let isHighlighted: Bool
        public let labelInsideBar: Bool
        public let startISO: String
        public let endISO: String?
    }

    public let width: Double
    public let height: Double
    public let weekTicks: [WeekTick]
    public let rows: [RowItem]

    public static func compute(
        model: ChatChartModel,
        width: Double,
        textScale: Double = 1.0
    ) -> TimelineChartLayout {
        let count = model.labels.count
        var minDay = Int.max
        var maxDay = Int.min
        var parsedRows: [(start: Int, end: Int?, startISO: String, endISO: String?)] = []

        for r in 0..<count {
            let startISO = model.series[0].values[r].dateValue ?? ""
            let endISO = model.series.count >= 2 ? model.series[1].values[r].dateValue : nil
            let sDay = ChatChartParser.daysSinceEpoch(isoDate: startISO) ?? 0
            let eDay = endISO.flatMap { ChatChartParser.daysSinceEpoch(isoDate: $0) }
            minDay = min(minDay, sDay)
            maxDay = max(maxDay, eDay ?? sDay)
            parsedRows.append((sDay, eDay, startISO, endISO))
        }

        if minDay == Int.max { minDay = 0; maxDay = 7 }
        let spanDays = max(7, maxDay - minDay + 4)
        let padStart = minDay
        let padEnd = padStart + spanDays

        func xFor(_ day: Int) -> Double {
            let frac = Double(day - padStart) / Double(max(1, padEnd - padStart))
            return max(6, min(width - 12, frac * (width - 18) + 6))
        }

        // Weekly grid ticks, thinned if span is many weeks.
        let totalWeeks = max(1, Int(ceil(Double(spanDays) / 7.0)))
        let maxTicks = max(2, Int(floor(width / (58 * textScale))))
        let weekStep = max(1, Int(ceil(Double(totalWeeks) / Double(maxTicks))))
        var weekTicks: [WeekTick] = []
        var lastMonth = -1
        var w = 0
        while w * 7 <= spanDays {
            let day = padStart + w * 7
            let cal = ChatChartParser.calendarDate(fromDaysSinceEpoch: day)
            let label = cal.month != lastMonth
                ? "\(cal.day) \(ChatChartParser.shortMonthName(cal.month))"
                : "\(cal.day)"
            lastMonth = cal.month
            weekTicks.append(WeekTick(x: xFor(day), label: label))
            w += weekStep
        }

        let headerH = 28.0 * textScale
        let rowStep = 44.0 * textScale
        let barH = 30.0 * textScale
        let highlightRow = model.highlightedRowIndex

        var rows: [RowItem] = []
        for (i, pr) in parsedRows.enumerated() {
            let y = headerH + Double(i) * rowStep + 6
            let sx = xFor(pr.start)
            let isMilestone = pr.end == nil || pr.end == pr.start
            let ex = isMilestone ? sx : max(sx + 10, xFor(pr.end ?? pr.start))
            let approxLabelW = Double(model.labels[i].count) * 7.8 * textScale + 20
            let inside = !isMilestone && (ex - sx) >= approxLabelW
            rows.append(RowItem(
                rowIndex: i,
                label: model.labels[i],
                startX: sx,
                endX: ex,
                y: y,
                height: barH,
                isMilestone: isMilestone,
                isHighlighted: i == highlightRow,
                labelInsideBar: inside,
                startISO: pr.startISO,
                endISO: pr.endISO
            ))
        }

        let totalH = headerH + Double(max(1, count)) * rowStep + 10
        return TimelineChartLayout(width: width, height: totalH, weekTicks: weekTicks, rows: rows)
    }
}

// MARK: - Scatter layout

public struct ScatterChartLayout: Equatable, Sendable {
    public struct DotItem: Equatable, Sendable {
        public let rowIndex: Int
        public let label: String
        public let point: ChartPoint
        public let xValue: Double
        public let yValue: Double
        public let isHighlighted: Bool
        public let showLabel: Bool
    }

    public let width: Double
    public let height: Double
    public let plotRect: ChartRect
    public let xTicks: [(x: Double, label: String, isZero: Bool)]
    public let yTicks: [(y: Double, label: String, isZero: Bool)]
    public let dots: [DotItem]

    public static func == (lhs: ScatterChartLayout, rhs: ScatterChartLayout) -> Bool {
        lhs.width == rhs.width && lhs.height == rhs.height && lhs.plotRect == rhs.plotRect && lhs.dots == rhs.dots
    }

    public static func compute(
        model: ChatChartModel,
        width: Double,
        height: Double,
        textScale: Double = 1.0
    ) -> ScatterChartLayout {
        let leftPad = 38.0 * textScale
        let rightPad = 18.0
        let topPad = 20.0 * textScale
        let bottomPad = 28.0 * textScale
        let plotRect = ChartRect(
            x: leftPad, y: topPad,
            width: max(40, width - leftPad - rightPad),
            height: max(40, height - topPad - bottomPad)
        )

        guard model.series.count >= 2 else {
            return ScatterChartLayout(width: width, height: height, plotRect: plotRect, xTicks: [], yTicks: [], dots: [])
        }
        let xs = model.series[0].values.compactMap(\.numberValue)
        let ys = model.series[1].values.compactMap(\.numberValue)
        let xScale = ChatChartLayoutMath.axisScale(values: xs, mustIncludeZero: false, targetTicks: 4)
        let yScale = ChatChartLayoutMath.axisScale(values: ys, mustIncludeZero: false, targetTicks: 4)

        let xSpan = max(1e-9, xScale.max - xScale.min)
        let ySpan = max(1e-9, yScale.max - yScale.min)
        func px(_ v: Double) -> Double { plotRect.minX + plotRect.width * (v - xScale.min) / xSpan }
        func py(_ v: Double) -> Double { plotRect.minY + plotRect.height * (1.0 - (v - yScale.min) / ySpan) }

        let xTicks = xScale.ticks.map { (px($0), ChatChartFormatter.axisTick($0, step: xScale.step), $0 == 0) }
        let yTicks = yScale.ticks.map { (py($0), ChatChartFormatter.axisTick($0, step: yScale.step), $0 == 0) }

        let highlightRow = model.highlightedRowIndex
        var dots: [DotItem] = []
        var placedLabelRects: [ChartRect] = []

        for r in model.labels.indices {
            guard r < model.series[0].values.count,
                  r < model.series[1].values.count,
                  let xv = model.series[0].values[r].numberValue,
                  let yv = model.series[1].values[r].numberValue else { continue }
            let pt = ChartPoint(x: px(xv), y: py(yv))
            let isHi = r == highlightRow
            let estW = Double(model.labels[r].count) * 7.2 * textScale + 8
            let estH = 15.0 * textScale
            let cand = ChartRect(x: pt.x + 8, y: pt.y - estH / 2, width: estW, height: estH)
            let overlaps = placedLabelRects.contains { rect in
                !(cand.maxX < rect.minX || cand.minX > rect.maxX || cand.maxY < rect.minY || cand.minY > rect.maxY)
            }
            let fitsRight = cand.maxX <= width - 4
            let show = isHi || (!overlaps && fitsRight && model.labels.count <= 24)
            if show { placedLabelRects.append(cand) }
            dots.append(DotItem(
                rowIndex: r, label: model.labels[r], point: pt,
                xValue: xv, yValue: yv, isHighlighted: isHi, showLabel: show
            ))
        }

        return ScatterChartLayout(
            width: width, height: height, plotRect: plotRect,
            xTicks: xTicks, yTicks: yTicks, dots: dots
        )
    }

    public func nearestIndex(to point: ChartPoint) -> Int? {
        guard !dots.isEmpty else { return nil }
        var best = dots[0].rowIndex
        var bestDist = hypot(dots[0].point.x - point.x, dots[0].point.y - point.y)
        for d in dots.dropFirst() {
            let dist = hypot(d.point.x - point.x, d.point.y - point.y)
            if dist < bestDist {
                bestDist = dist
                best = d.rowIndex
            }
        }
        return best
    }
}
