import HerdrKit
import SwiftUI

/// Renders a validated `ChatChartModel` directly in the chat stream (no box, no border,
/// no shadow), matching `v2-A.png`, `v2-C.png`, and `v2-H.png`. Supports tap and
/// press-drag scrubbing without stealing vertical scrolling, keyboard arrow stepping,
/// VoiceOver summary + "Show as table", "Copy table", Dynamic Type, and Reduce Motion.
struct ChatChartView: View {
    let chart: ChatChartModel
    let tone: ChatMarkdownTone

    @Environment(\.chatTextScale) private var chatTextScale
    @Environment(\.chatLinksFiles) private var chatLinksFiles
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showTable = false
    @State private var inspectedRow: Int?
    @State private var inspectedCol: Int?
    @State private var availableWidth: CGFloat = 0

    /// Same text scale as `ChatMarkdownBlocksView` (`Typography` already applies `Typography.scale`).
    private var textScale: CGFloat { chatTextScale * tone.scale }

    private var hasHeaderText: Bool {
        (chart.title?.isEmpty == false) || (chart.unit?.isEmpty == false)
    }

    private var isInspecting: Bool {
        guard !showTable, let row = inspectedRow else { return false }
        return row >= 0 && row < chart.labels.count
    }

    private var effectiveWidth: CGFloat {
        max(240, availableWidth > 0 ? availableWidth : 340)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            if hasHeaderText || showTable {
                headerRow
                    .opacity(isInspecting ? 0 : 1)
                    .allowsHitTesting(!isInspecting)
                    .overlay(alignment: .leading) {
                        if isInspecting, let row = inspectedRow, row < chart.labels.count {
                            readoutOverlay(row: row, col: inspectedCol)
                        }
                    }
            }
            if showTable {
                ChatMarkdownTable(
                    header: chart.tableHeader,
                    rows: chart.tableRows,
                    style: .chat(tone: tone, textScale: textScale, linkFiles: chatLinksFiles)
                )
            } else {
                chartSurface
                    .overlay(alignment: .topLeading) {
                        if !hasHeaderText, isInspecting, let row = inspectedRow, row < chart.labels.count {
                            readoutOverlay(row: row, col: inspectedCol)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Palette.ground.opacity(0.88), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .padding(.top, 2)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if !hasHeaderText && !isInspecting {
                            chartMenuButton
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isImage)
                    .accessibilityLabel(chart.accessibilityTitle)
                    .accessibilityValue(chart.summary)
                    .accessibilityIdentifier("chat-chart-\(chart.type.rawValue)")
                    .accessibilityAction(named: "Show as table") { toggleTable() }
                    .accessibilityAction(named: "Copy table") { copyTable() }
                    .focusable()
                    .onKeyPress(.leftArrow) {
                        stepInspection(delta: -1)
                        return .handled
                    }
                    .onKeyPress(.rightArrow) {
                        stepInspection(delta: 1)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        clearInspection()
                        return .handled
                    }
                    .contextMenu {
                        Button { toggleTable() } label: {
                            Label(showTable ? "Show as chart" : "Show as table",
                                  systemImage: showTable ? "chart.bar" : "tablecells")
                        }
                        Button { copyTable() } label: {
                            Label("Copy table", systemImage: "doc.on.doc")
                        }
                    }
            }
            if let note = chart.note, !note.isEmpty {
                Text(note)
                    .font(Typography.app(12.5 * textScale))
                    .foregroundStyle(Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .padding(.vertical, DesignTokens.Space.stackTight)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-chart-container-\(chart.type.rawValue)")
    }

    // MARK: - Header & Readout

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
            if textScale > 1.35 {
                VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                    if let title = chart.title, !title.isEmpty {
                        Text(title)
                            .font(Typography.app(15 * textScale, .semibold))
                            .foregroundStyle(tone.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let unit = chart.unit, !unit.isEmpty {
                        Text(unit)
                            .font(Typography.app(13.5 * textScale))
                            .foregroundStyle(Palette.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            } else {
                if let title = chart.title, !title.isEmpty {
                    Text(title)
                        .font(Typography.app(15 * textScale, .semibold))
                        .foregroundStyle(tone.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: DesignTokens.Space.stackSmall)
                if let unit = chart.unit, !unit.isEmpty {
                    Text(unit)
                        .font(Typography.app(13.5 * textScale))
                        .foregroundStyle(Palette.textDim)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            chartMenuButton
        }
    }

    private var chartMenuButton: some View {
        Menu {
            Button { toggleTable() } label: {
                Label(showTable ? "Show as chart" : "Show as table",
                      systemImage: showTable ? "chart.bar" : "tablecells")
            }
            Button { copyTable() } label: {
                Label("Copy table", systemImage: "doc.on.doc")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13 * min(textScale, 1.4), weight: .semibold))
                .foregroundStyle(Palette.textFaint)
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Chart options")
        .accessibilityIdentifier("chat-chart-menu-\(chart.type.rawValue)")
    }

    /// Single-line readout rendered in place of the header (or inside the plot when there is
    /// no header), so inspecting, scrubbing, or clearing never changes the chart's height.
    private func readoutOverlay(row: Int, col: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackLarge) {
            Text(chart.labels[row])
                .font(Typography.app(13.5 * textScale, .semibold))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
                .truncationMode(.tail)
            if chart.type == .heatmap, let col, col < chart.series.count {
                let s = chart.series[col]
                let val = s.rawValues.indices.contains(row) ? s.rawValues[row] : "—"
                Text("\(s.name): \(val)")
                    .font(Typography.app(13.5 * textScale))
                    .monospacedDigit()
                    .foregroundStyle(Palette.textDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                ForEach(Array(chart.series.prefix(4).enumerated()), id: \.offset) { sIdx, s in
                    let val = s.rawValues.indices.contains(row) && !s.rawValues[row].isEmpty
                        ? s.rawValues[row] : "—"
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Palette.chartSeriesColor(at: sIdx))
                            .frame(width: 6, height: 6)
                        if chart.series.count > 1 {
                            Text(s.name)
                                .font(Typography.app(12.5 * textScale))
                                .foregroundStyle(Palette.textDim)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Text(val)
                            .font(Typography.app(13.5 * textScale, .semibold))
                            .monospacedDigit()
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .truncationMode(.tail)
        .contentShape(Rectangle())
        .onTapGesture { clearInspection() }
    }

    // MARK: - Chart Surface Dispatch

    @ViewBuilder
    private var chartSurface: some View {
        switch chart.type {
        case .line:
            lineChartView
        case .bars:
            if BarsChartLayout.shouldUseRankingLayout(
                model: chart, width: Double(effectiveWidth), textScale: Double(textScale)
            ) {
                rankingChartView
            } else {
                barsChartView(stacked: false)
            }
        case .stacked:
            barsChartView(stacked: true)
        case .ranking:
            rankingChartView
        case .parts:
            partsChartView
        case .change:
            changeChartView
        case .timeline:
            timelineChartView
        case .heatmap:
            heatmapChartView
        case .scatter:
            scatterChartView
        }
    }

    // MARK: - 1. Line Chart

    private var lineChartView: some View {
        let normalH = max(180, 196 * min(textScale, 1.35))
        let h = chart.isAllZero ? min(64, normalH / 3) : normalH
        return Canvas { context, size in
            let layout = LineChartLayout.compute(
                model: chart, width: Double(size.width), height: Double(size.height), textScale: Double(textScale)
            )
            // Grid lines & y-axis tick labels.
            for grid in layout.gridLines {
                var p = Path()
                p.move(to: CGPoint(x: 0, y: grid.y))
                p.addLine(to: CGPoint(x: layout.plotRect.maxX + 12, y: grid.y))
                context.stroke(p, with: .color(grid.isZero ? Palette.hairline : Palette.hairlineQuiet), lineWidth: 1)
                if !grid.isZero {
                    context.draw(
                        Text(grid.label)
                            .font(Typography.app(12 * textScale))
                            .monospacedDigit()
                            .foregroundStyle(Palette.textFaint),
                        at: CGPoint(x: 0, y: grid.y - 4),
                        anchor: .bottomLeading
                    )
                }
            }

            // Soft fill under primary series.
            if let primary = layout.series.first(where: \.isPrimary) ?? layout.series.first {
                for run in primary.runs where run.points.count >= 2 {
                    var fillPath = curvePath(for: run)
                    if let last = run.points.last {
                        fillPath.addLine(to: CGPoint(x: last.x, y: layout.zeroY))
                        fillPath.addLine(to: CGPoint(x: run.start.x, y: layout.zeroY))
                        fillPath.closeSubpath()
                        context.fill(fillPath, with: .color(Palette.brand.opacity(0.13)))
                    }
                }
            }

            // Secondary series first, then primary on top.
            let ordered = layout.series.sorted { !$0.isPrimary && $1.isPrimary }
            for s in ordered {
                let color: Color = s.isPrimary
                    ? Palette.brand
                    : (layout.series.count == 2 ? Palette.textFaint : Palette.chartSeriesColor(at: s.seriesIndex))
                let strokeStyle: StrokeStyle = s.isPrimary
                    ? StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round)
                    : StrokeStyle(lineWidth: 2, lineCap: .round, dash: layout.series.count == 2 ? [1, 6] : [])
                for run in s.runs {
                    if run.points.count >= 2 {
                        context.stroke(curvePath(for: run), with: .color(color), style: strokeStyle)
                    } else if let only = run.points.first {
                        let dot = CGRect(x: only.x - 3.5, y: only.y - 3.5, width: 7, height: 7)
                        context.fill(Path(ellipseIn: dot), with: .color(color))
                    }
                }

                // End point dot + direct end label.
                if let end = s.endPoint {
                    if s.isPrimary {
                        let halo = CGRect(x: end.x - 9, y: end.y - 9, width: 18, height: 18)
                        context.fill(Path(ellipseIn: halo), with: .color(Palette.brand.opacity(0.25)))
                        let dot = CGRect(x: end.x - 4.5, y: end.y - 4.5, width: 9, height: 9)
                        context.fill(Path(ellipseIn: dot), with: .color(Palette.text))
                    } else {
                        let dot = CGRect(x: end.x - 3.5, y: end.y - 3.5, width: 7, height: 7)
                        context.fill(Path(ellipseIn: dot), with: .color(color))
                    }
                    if let val = s.endValueLabel, let labelY = s.endLabelY {
                        let lx = min(size.width - 4, CGFloat(end.x) + 12)
                        let ly = CGFloat(labelY)
                        context.draw(
                            Text(val)
                                .font(Typography.app((s.isPrimary ? 15 : 13.5) * textScale, .semibold))
                                .monospacedDigit()
                                .foregroundStyle(s.isPrimary ? Palette.text : Palette.textDim),
                            at: CGPoint(x: lx, y: ly),
                            anchor: .leading
                        )
                        if layout.series.count > 1 {
                            context.draw(
                                Text(s.name)
                                    .font(Typography.app(12 * textScale))
                                    .foregroundStyle(s.isPrimary ? Palette.textDim : Palette.textFaint),
                                at: CGPoint(x: lx, y: ly + 15 * textScale),
                                anchor: .leading
                            )
                        }
                    }
                }
            }

            // Active scrub vertical guide + point markers.
            if let active = inspectedRow, active < layout.xPositions.count {
                let x = layout.xPositions[active]
                var guide = Path()
                guide.move(to: CGPoint(x: x, y: layout.plotRect.minY))
                guide.addLine(to: CGPoint(x: x, y: layout.plotRect.maxY))
                context.stroke(guide, with: .color(Palette.hairline), lineWidth: 1)
                for s in layout.series where active < s.points.count {
                    if let pt = s.points[active] {
                        let c = CGRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9, height: 9)
                        context.fill(Path(ellipseIn: c), with: .color(Palette.text))
                        context.stroke(Path(ellipseIn: c), with: .color(Palette.brand), lineWidth: 2)
                    }
                }
            }

            // X-axis labels.
            for xl in layout.xLabels {
                let anchor: UnitPoint = xl.index == 0 ? .bottomLeading : .bottom
                context.draw(
                    Text(xl.text)
                        .font(Typography.app(12.5 * textScale, xl.isHighlighted ? .semibold : .regular))
                        .foregroundStyle(xl.isHighlighted ? Palette.text : Palette.textFaint),
                    at: CGPoint(x: CGFloat(xl.x), y: size.height - 2),
                    anchor: anchor
                )
            }
        }
        .frame(height: h)
        .modifier(ChartScrubModifier(
            onTap: { pt in
                let layout = LineChartLayout.compute(
                    model: chart, width: Double(effectiveWidth), height: Double(h), textScale: Double(textScale)
                )
                if let idx = layout.nearestIndex(forX: Double(pt.x)) {
                    toggleInspection(row: idx)
                }
            },
            onScrub: { pt in
                let layout = LineChartLayout.compute(
                    model: chart, width: Double(effectiveWidth), height: Double(h), textScale: Double(textScale)
                )
                if let idx = layout.nearestIndex(forX: Double(pt.x)) {
                    setInspection(row: idx)
                }
            }
        ))
    }

    // MARK: - 2 & 3. Bars & Stacked Bars

    private func barsChartView(stacked: Bool) -> some View {
        let normalH = max(180, 210 * min(textScale, 1.35))
        let h = chart.isAllZero ? min(68, normalH / 3) : normalH
        let needsLegend = stacked || chart.series.count > 1
        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            Canvas { context, size in
                let layout = BarsChartLayout.compute(
                    model: chart, width: Double(size.width), height: Double(size.height),
                    stacked: stacked, textScale: Double(textScale)
                )
                var base = Path()
                let baseY = CGFloat(layout.baselineY)
                base.move(to: CGPoint(x: 0, y: baseY))
                base.addLine(to: CGPoint(x: size.width, y: baseY))
                context.stroke(base, with: .color(Palette.hairline), lineWidth: 1)

                for bar in layout.bars {
                    let cgRect = CGRect(x: bar.rect.x, y: bar.rect.y, width: bar.rect.width, height: bar.rect.height)
                    let isSelected = inspectedRow == bar.rowIndex
                    let fillColor: Color
                    if stacked || chart.series.count > 1 {
                        fillColor = Palette.chartSeriesColor(at: bar.seriesIndex)
                    } else {
                        fillColor = (bar.isHighlighted || isSelected) ? Palette.brand : Palette.chartQuietBar
                    }
                    let radius = stacked ? min(4, cgRect.width / 2, cgRect.height / 2) : min(8, cgRect.width / 2, cgRect.height / 2)
                    let path = stacked
                        ? Path(roundedRect: cgRect, cornerRadius: radius)
                        : topRoundedBarPath(cgRect, radius: radius, negative: bar.isNegative)
                    context.fill(path, with: .color(fillColor))

                    if bar.showValueLabel {
                        let labelY = bar.isNegative ? cgRect.maxY + 4 : cgRect.minY - 5
                        let anchor: UnitPoint = bar.isNegative ? .top : .bottom
                        context.draw(
                            Text(bar.valueLabel)
                                .font(Typography.app((bar.isHighlighted ? 14 : 12.5) * textScale,
                                                     bar.isHighlighted ? .semibold : .regular))
                                .monospacedDigit()
                                .foregroundStyle(bar.isHighlighted ? Palette.text : Palette.textDim),
                            at: CGPoint(x: cgRect.midX, y: labelY),
                            anchor: anchor
                        )
                    }
                }

                for xl in layout.xLabels {
                    context.draw(
                        Text(xl.text)
                            .font(Typography.app(12.5 * textScale, xl.isHighlighted ? .semibold : .regular))
                            .foregroundStyle(xl.isHighlighted ? Palette.text : Palette.textFaint),
                        at: CGPoint(x: CGFloat(xl.centerX), y: size.height - 2),
                        anchor: .bottom
                    )
                }
            }
            .frame(height: h)
            .modifier(ChartScrubModifier(
                onTap: { pt in
                    let layout = BarsChartLayout.compute(
                        model: chart, width: Double(effectiveWidth), height: Double(h),
                        stacked: stacked, textScale: Double(textScale)
                    )
                    if let idx = layout.nearestIndex(forX: Double(pt.x)) {
                        toggleInspection(row: idx)
                    }
                },
                onScrub: { pt in
                    let layout = BarsChartLayout.compute(
                        model: chart, width: Double(effectiveWidth), height: Double(h),
                        stacked: stacked, textScale: Double(textScale)
                    )
                    if let idx = layout.nearestIndex(forX: Double(pt.x)) {
                        setInspection(row: idx)
                    }
                }
            ))

            if needsLegend {
                seriesLegend(names: chart.series.map(\.name))
            }
        }
    }

    // MARK: - 4. Ranking (Horizontal Bars)

    private var rankingChartView: some View {
        let series = chart.series.first
        let values = series?.values.map { $0.numberValue ?? 0 } ?? []
        let maxVal = max(1e-9, values.map { max(0, $0) }.max() ?? 1)
        let highlightRow = chart.highlightedRowIndex

        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
            ForEach(Array(chart.labels.enumerated()), id: \.offset) { idx, label in
                let val = idx < values.count ? values[idx] : 0
                let raw = (series?.rawValues.indices.contains(idx) == true && !(series?.rawValues[idx].isEmpty ?? true))
                    ? (series?.rawValues[idx] ?? "")
                    : ChatChartFormatter.number(val)
                let isHi = idx == highlightRow || idx == inspectedRow
                let ratio = CGFloat(max(0, min(1, val / maxVal)))

                VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
                    HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
                        Text(label)
                            .font(Typography.app(14.5 * textScale))
                            .foregroundStyle(tone.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: DesignTokens.Space.stackSmall)
                        Text(raw)
                            .font(Typography.app(14.5 * textScale, .semibold))
                            .monospacedDigit()
                            .foregroundStyle(isHi ? Palette.text : Palette.textDim)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Palette.hairlineQuiet)
                                .frame(height: 10)
                            Capsule()
                                .fill(isHi ? Palette.brand : Palette.chartQuietBar)
                                .frame(width: max(val > 0 ? 4 : 0, geo.size.width * ratio), height: 10)
                        }
                    }
                    .frame(height: 10)
                }
                .contentShape(Rectangle())
                .onTapGesture { toggleInspection(row: idx) }
            }
        }
    }

    // MARK: - 5. Parts (Segmented Bar + List)

    private var partsChartView: some View {
        let series = chart.series.first
        let values = series?.values.map { max(0, $0.numberValue ?? 0) } ?? []
        let total = max(1e-9, values.reduce(0, +))
        let gap: CGFloat = 4
        let barHeight = max(44, 52 * min(textScale, 1.3))
        let highlightRow = chart.highlightedRowIndex ?? 0
        func partColor(at idx: Int) -> Color {
            if idx == highlightRow { return Palette.brand }
            let quietRank = idx < highlightRow ? idx + 1 : idx
            return Palette.chartSeriesColor(at: quietRank)
        }

        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
            GeometryReader { geo in
                let usableW = max(20, geo.size.width - gap * CGFloat(max(0, values.count - 1)))
                HStack(spacing: gap) {
                    ForEach(Array(values.enumerated()), id: \.offset) { idx, val in
                        let segRatio = total.isFinite && total > 0 ? max(0, min(1, val / total)) : 0
                        let segW = usableW * CGFloat(segRatio)
                        let pct = Int((segRatio * 100).rounded())
                        let color = partColor(at: idx)
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(color)
                            if idx == highlightRow && segW >= 54 * min(textScale, 1.2) {
                                Text("\(pct)%")
                                    .font(Typography.app(17 * min(textScale, 1.25), .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(Palette.onAccent)
                                    .padding(.leading, 12)
                            }
                        }
                        .frame(width: max(3, segW), height: barHeight)
                        .onTapGesture { toggleInspection(row: idx) }
                    }
                }
            }
            .frame(height: barHeight)

            VStack(spacing: 0) {
                ForEach(Array(chart.labels.enumerated()), id: \.offset) { idx, label in
                    let val = idx < values.count ? values[idx] : 0
                    let segRatio = total.isFinite && total > 0 ? max(0, min(1, val / total)) : 0
                    let pct = Int((segRatio * 100).rounded())
                    let raw = (series?.rawValues.indices.contains(idx) == true && !(series?.rawValues[idx].isEmpty ?? true))
                        ? (series?.rawValues[idx] ?? "")
                        : ChatChartFormatter.number(val)
                    if idx > 0 {
                        Rectangle().fill(Palette.hairlineQuiet).frame(height: 1)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
                        Circle()
                            .fill(partColor(at: idx))
                            .frame(width: 10, height: 10)
                        Text(label)
                            .font(Typography.app(14.5 * textScale))
                            .foregroundStyle(tone.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: DesignTokens.Space.stackSmall)
                        Text(raw)
                            .font(Typography.app(14 * textScale))
                            .monospacedDigit()
                            .foregroundStyle(Palette.textDim)
                        Text("\(pct)%")
                            .font(Typography.app(14.5 * textScale, .semibold))
                            .monospacedDigit()
                            .foregroundStyle(Palette.text)
                            .frame(minWidth: 42 * min(textScale, 1.3), alignment: .trailing)
                    }
                    .padding(.vertical, DesignTokens.Space.stackMedium)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleInspection(row: idx) }
                }
            }
        }
    }

    // MARK: - 6. Change (Dumbbell)

    private var changeChartView: some View {
        let beforeSeries = chart.series.first
        let afterSeries = chart.series.count >= 2 ? chart.series[1] : nil
        let allNums = chart.series.flatMap { $0.values.compactMap(\.numberValue) }
        let minVal = min(0, allNums.min() ?? 0)
        let maxVal = max(1e-9, allNums.max() ?? 1)
        let span = max(1e-9, maxVal - minVal)

        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
            ForEach(Array(chart.labels.enumerated()), id: \.offset) { idx, label in
                let bVal = beforeSeries?.values.indices.contains(idx) == true ? beforeSeries?.values[idx].numberValue : nil
                let aVal = afterSeries?.values.indices.contains(idx) == true ? afterSeries?.values[idx].numberValue : nil
                let bRaw = beforeSeries?.rawValues.indices.contains(idx) == true ? beforeSeries?.rawValues[idx] : nil
                let aRaw = afterSeries?.rawValues.indices.contains(idx) == true ? afterSeries?.rawValues[idx] : nil

                HStack(alignment: .center, spacing: DesignTokens.Space.stackMedium) {
                    Text(label)
                        .font(Typography.app(14 * textScale))
                        .foregroundStyle(tone.ink)
                        .frame(width: min(100 * textScale, effectiveWidth * 0.28), alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)

                    GeometryReader { geo in
                        let pad: CGFloat = 34 * min(textScale, 1.2)
                        let trackW = max(30, geo.size.width - pad * 2)
                        let xPos: (Double) -> CGFloat = { v in
                            pad + trackW * CGFloat((v - minVal) / span)
                        }
                        ZStack {
                            if let b = bVal, let a = aVal {
                                let bx = xPos(b)
                                let ax = xPos(a)
                                Path { p in
                                    p.move(to: CGPoint(x: bx, y: geo.size.height / 2))
                                    p.addLine(to: CGPoint(x: ax, y: geo.size.height / 2))
                                }
                                .stroke(Palette.hairline, style: StrokeStyle(lineWidth: 5, lineCap: .round))

                                Circle()
                                    .fill(Palette.textFaint)
                                    .frame(width: 12, height: 12)
                                    .position(x: bx, y: geo.size.height / 2)

                                Circle()
                                    .fill(Palette.brand)
                                    .frame(width: 16, height: 16)
                                    .position(x: ax, y: geo.size.height / 2)

                                let aOnLeft = ax <= bx
                                Text(aRaw ?? ChatChartFormatter.number(a))
                                    .font(Typography.app(13.5 * textScale, .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(Palette.text)
                                    .position(x: aOnLeft ? max(16, ax - 24) : min(geo.size.width - 16, ax + 24),
                                              y: geo.size.height / 2)

                                Text(bRaw ?? ChatChartFormatter.number(b))
                                    .font(Typography.app(13 * textScale))
                                    .monospacedDigit()
                                    .foregroundStyle(Palette.textDim)
                                    .position(x: aOnLeft ? min(geo.size.width - 16, bx + 22) : max(16, bx - 22),
                                              y: geo.size.height / 2)
                            }
                        }
                    }
                    .frame(height: 28 * min(textScale, 1.3))
                }
                .contentShape(Rectangle())
                .onTapGesture { toggleInspection(row: idx) }
            }

            HStack(spacing: DesignTokens.Space.screenInset) {
                if let afterName = afterSeries?.name {
                    legendDot(color: Palette.brand, label: afterName)
                }
                if let beforeName = beforeSeries?.name {
                    legendDot(color: Palette.textFaint, label: beforeName)
                }
            }
            .padding(.top, DesignTokens.Space.stackTight)
        }
    }

    // MARK: - 7. Timeline (Gantt / Plan)

    private var timelineChartView: some View {
        let initialLayout = TimelineChartLayout.compute(
            model: chart, width: Double(effectiveWidth), textScale: Double(textScale)
        )
        return Canvas { context, size in
            let layout = TimelineChartLayout.compute(
                model: chart, width: Double(size.width), textScale: Double(textScale)
            )
            for tick in layout.weekTicks {
                let tx = CGFloat(tick.x)
                var line = Path()
                line.move(to: CGPoint(x: tx, y: 22 * textScale))
                line.addLine(to: CGPoint(x: tx, y: size.height))
                context.stroke(line, with: .color(Palette.hairlineQuiet), lineWidth: 1)
                context.draw(
                    Text(tick.label)
                        .font(Typography.app(12 * textScale))
                        .foregroundStyle(Palette.textFaint),
                    at: CGPoint(x: tx, y: 2),
                    anchor: .topLeading
                )
            }

            for row in layout.rows {
                let sx = CGFloat(row.startX)
                let ex = CGFloat(row.endX)
                let ry = CGFloat(row.y)
                let rh = CGFloat(row.height)
                let midY = ry + rh / 2
                if row.isMilestone {
                    let r: CGFloat = 8
                    let circle = CGRect(x: sx - r, y: midY - r, width: r * 2, height: r * 2)
                    context.fill(Path(ellipseIn: circle), with: .color(Palette.text))
                    let onLeft = sx > size.width * 0.45
                    context.draw(
                        Text(row.label)
                            .font(Typography.app(13.5 * textScale, .semibold))
                            .foregroundStyle(Palette.text),
                        at: CGPoint(x: onLeft ? sx - 14 : sx + 14, y: midY),
                        anchor: onLeft ? .trailing : .leading
                    )
                } else {
                    let rect = CGRect(x: sx, y: ry, width: max(10, ex - sx), height: rh)
                    let pill = Path(roundedRect: rect, cornerRadius: 9)
                    let isHi = row.isHighlighted || inspectedRow == row.rowIndex
                    let fillColor: Color = isHi ? Palette.brand : (row.rowIndex == 0 ? Palette.chartQuietBar : Palette.surfaceRaised)
                    context.fill(pill, with: .color(fillColor))
                    if !isHi && row.rowIndex > 0 {
                        context.stroke(pill, with: .color(Palette.hairline), lineWidth: 1)
                    }
                    if row.labelInsideBar {
                        context.draw(
                            Text(row.label)
                                .font(Typography.app(13 * textScale, .medium))
                                .foregroundStyle(Palette.text),
                            at: CGPoint(x: rect.minX + 10, y: midY),
                            anchor: .leading
                        )
                    } else {
                        let placeLeft = rect.minX > size.width * 0.4
                        context.draw(
                            Text(row.label)
                                .font(Typography.app(13 * textScale, .medium))
                                .foregroundStyle(Palette.text),
                            at: CGPoint(x: placeLeft ? rect.minX - 8 : rect.maxX + 8, y: midY),
                            anchor: placeLeft ? .trailing : .leading
                        )
                    }
                }
            }
        }
        .frame(height: CGFloat(initialLayout.height))
        .modifier(ChartScrubModifier(
            onTap: { pt in
                let layout = TimelineChartLayout.compute(
                    model: chart, width: Double(effectiveWidth), textScale: Double(textScale)
                )
                if let hit = layout.rows.min(by: { abs(($0.y + $0.height / 2) - Double(pt.y)) < abs(($1.y + $1.height / 2) - Double(pt.y)) }) {
                    toggleInspection(row: hit.rowIndex)
                }
            },
            onScrub: { pt in
                let layout = TimelineChartLayout.compute(
                    model: chart, width: Double(effectiveWidth), textScale: Double(textScale)
                )
                if let hit = layout.rows.min(by: { abs(($0.y + $0.height / 2) - Double(pt.y)) < abs(($1.y + $1.height / 2) - Double(pt.y)) }) {
                    setInspection(row: hit.rowIndex)
                }
            }
        ))
    }

    // MARK: - 8. Heatmap

    private var heatmapChartView: some View {
        let rowCount = chart.labels.count
        let colCount = chart.series.count
        let allValues = chart.series.flatMap { $0.values.compactMap(\.numberValue) }
        let maxVal = max(1e-9, allValues.max() ?? 1)
        let labelColW = min(max(44 * textScale, 40), effectiveWidth * 0.24)
        let gap: CGFloat = 4
        let normalCellH = max(24, 30 * min(textScale, 1.25))
        let cellH = chart.isAllZero ? min(10, normalCellH / 3) : normalCellH
        let footerH = 26 * textScale
        let totalH = CGFloat(rowCount) * cellH + CGFloat(max(0, rowCount - 1)) * gap + footerH
        let highlightRow = chart.highlightedRowIndex

        return Canvas { context, size in
            let gridW = max(40, size.width - labelColW)
            let shownCols = ChatChartLayoutMath.thinnedIndices(
                count: colCount,
                availableWidth: Double(gridW),
                minLabelSpacing: Double(44 * textScale)
            )
            let cellW = max(6, (size.width - labelColW - gap * CGFloat(max(0, colCount - 1))) / CGFloat(max(1, colCount)))

            for r in 0..<rowCount {
                let y = CGFloat(r) * (cellH + gap)
                let isHiRow = r == highlightRow || r == inspectedRow
                context.draw(
                    Text(chart.labels[r])
                        .font(Typography.app(13 * textScale, isHiRow ? .semibold : .regular))
                        .foregroundStyle(isHiRow ? Palette.text : Palette.textDim),
                    at: CGPoint(x: 0, y: y + cellH / 2),
                    anchor: .leading
                )

                for c in 0..<colCount {
                    let x = labelColW + CGFloat(c) * (cellW + gap)
                    let rect = CGRect(x: x, y: y, width: cellW, height: cellH)
                    let rounded = Path(roundedRect: rect, cornerRadius: min(7, cellW / 3))
                    context.fill(rounded, with: .color(Palette.hairlineQuiet))
                    if r < chart.series[c].values.count, let v = chart.series[c].values[r].numberValue, v > 0 {
                        let norm = max(0, min(1, v / maxVal))
                        let opacity = pow(norm, 1.25)
                        context.fill(rounded, with: .color(Palette.brand.opacity(opacity)))
                    }
                    if inspectedRow == r && inspectedCol == c {
                        context.stroke(rounded, with: .color(Palette.text), lineWidth: 1.5)
                    }
                }
            }

            for c in shownCols.sorted() {
                let cx = labelColW + CGFloat(c) * (cellW + gap) + cellW / 2
                context.draw(
                    Text(chart.series[c].name)
                        .font(Typography.app(12.5 * textScale))
                        .foregroundStyle(Palette.textFaint),
                    at: CGPoint(x: cx, y: size.height - 2),
                    anchor: .bottom
                )
            }
        }
        .frame(height: totalH)
        .modifier(ChartScrubModifier(
            onTap: { pt in
                let hit = heatmapCell(at: pt, width: effectiveWidth, labelColW: labelColW,
                                      rowCount: rowCount, colCount: colCount, cellH: cellH, gap: gap)
                if let (r, c) = hit {
                    if inspectedRow == r && inspectedCol == c {
                        clearInspection()
                    } else {
                        setInspection(row: r, col: c)
                    }
                }
            },
            onScrub: { pt in
                if let (r, c) = heatmapCell(at: pt, width: effectiveWidth, labelColW: labelColW,
                                            rowCount: rowCount, colCount: colCount, cellH: cellH, gap: gap) {
                    setInspection(row: r, col: c)
                }
            }
        ))
    }

    private func heatmapCell(
        at pt: CGPoint, width: CGFloat, labelColW: CGFloat,
        rowCount: Int, colCount: Int, cellH: CGFloat, gap: CGFloat
    ) -> (Int, Int)? {
        guard rowCount > 0, colCount > 0, pt.x >= labelColW else { return nil }
        let cellW = max(6, (width - labelColW - gap * CGFloat(max(0, colCount - 1))) / CGFloat(colCount))
        let r = Int(floor(pt.y / (cellH + gap)))
        let c = Int(floor((pt.x - labelColW) / (cellW + gap)))
        guard r >= 0, r < rowCount, c >= 0, c < colCount else { return nil }
        return (r, c)
    }

    // MARK: - 9. Scatter

    private var scatterChartView: some View {
        let normalH = max(190, 210 * min(textScale, 1.35))
        let h = chart.isAllZero ? min(68, normalH / 3) : normalH
        return Canvas { context, size in
            let layout = ScatterChartLayout.compute(
                model: chart, width: Double(size.width), height: Double(size.height), textScale: Double(textScale)
            )
            for yt in layout.yTicks {
                var p = Path()
                p.move(to: CGPoint(x: layout.plotRect.minX, y: yt.y))
                p.addLine(to: CGPoint(x: layout.plotRect.maxX, y: yt.y))
                context.stroke(p, with: .color(yt.isZero ? Palette.hairline : Palette.hairlineQuiet), lineWidth: 1)
                context.draw(
                    Text(yt.label)
                        .font(Typography.app(11.5 * textScale))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textFaint),
                    at: CGPoint(x: layout.plotRect.minX - 6, y: yt.y),
                    anchor: .trailing
                )
            }
            for xt in layout.xTicks {
                let xtx = CGFloat(xt.x)
                var p = Path()
                p.move(to: CGPoint(x: xtx, y: CGFloat(layout.plotRect.minY)))
                p.addLine(to: CGPoint(x: xtx, y: CGFloat(layout.plotRect.maxY)))
                context.stroke(p, with: .color(xt.isZero ? Palette.hairline : Palette.hairlineQuiet), lineWidth: 1)
                context.draw(
                    Text(xt.label)
                        .font(Typography.app(11.5 * textScale))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textFaint),
                    at: CGPoint(x: xtx, y: size.height - 2),
                    anchor: .bottom
                )
            }
            for dot in layout.dots {
                let isActive = dot.isHighlighted || dot.rowIndex == inspectedRow
                let r: CGFloat = isActive ? 6.5 : 5.0
                let dx = CGFloat(dot.point.x)
                let dy = CGFloat(dot.point.y)
                let rect = CGRect(x: dx - r, y: dy - r, width: r * 2, height: r * 2)
                if isActive {
                    let halo = rect.insetBy(dx: -4, dy: -4)
                    context.fill(Path(ellipseIn: halo), with: .color(Palette.brand.opacity(0.25)))
                }
                context.fill(Path(ellipseIn: rect), with: .color(isActive ? Palette.text : Palette.brand))
                if dot.showLabel || isActive {
                    context.draw(
                        Text(dot.label)
                            .font(Typography.app(12 * textScale, isActive ? .semibold : .regular))
                            .foregroundStyle(isActive ? Palette.text : Palette.textDim),
                        at: CGPoint(x: dx + r + 5, y: dy),
                        anchor: .leading
                    )
                }
            }
        }
        .frame(height: h)
        .modifier(ChartScrubModifier(
            onTap: { pt in
                let layout = ScatterChartLayout.compute(
                    model: chart, width: Double(effectiveWidth), height: Double(h), textScale: Double(textScale)
                )
                if let idx = layout.nearestIndex(to: ChartPoint(x: Double(pt.x), y: Double(pt.y))) {
                    toggleInspection(row: idx)
                }
            },
            onScrub: { pt in
                let layout = ScatterChartLayout.compute(
                    model: chart, width: Double(effectiveWidth), height: Double(h), textScale: Double(textScale)
                )
                if let idx = layout.nearestIndex(to: ChartPoint(x: Double(pt.x), y: Double(pt.y))) {
                    setInspection(row: idx)
                }
            }
        ))
    }

    // MARK: - Helpers

    private func seriesLegend(names: [String]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignTokens.Space.screenInset) {
                ForEach(Array(names.enumerated()), id: \.offset) { idx, name in
                    legendDot(color: Palette.chartSeriesColor(at: idx), label: name)
                }
            }
        }
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: DesignTokens.Space.stackSmall) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(label)
                .font(Typography.app(13 * textScale))
                .foregroundStyle(Palette.textDim)
        }
    }

    private func curvePath(for run: ChartCurveRun) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: run.start.x, y: run.start.y))
        for seg in run.segments {
            path.addCurve(
                to: CGPoint(x: seg.to.x, y: seg.to.y),
                control1: CGPoint(x: seg.c1.x, y: seg.c1.y),
                control2: CGPoint(x: seg.c2.x, y: seg.c2.y)
            )
        }
        return path
    }

    private func topRoundedBarPath(_ rect: CGRect, radius: CGFloat, negative: Bool) -> Path {
        let r = min(radius, rect.width / 2, rect.height / 2)
        var path = Path()
        if negative {
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
            path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY),
                              control: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
            path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r),
                              control: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        } else {
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
            path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY),
                              control: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
            path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r),
                              control: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }

    private func toggleTable() {
        withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
            showTable.toggle()
        }
    }

    private func copyTable() {
        ChatClipboard.write(chart.markdownTable)
        AccessibilityNotification.Announcement("Copied").post()
    }

    private func toggleInspection(row: Int, col: Int? = nil) {
        withAnimation(AppMotion.fade(reduceMotion: reduceMotion)) {
            if inspectedRow == row && inspectedCol == col {
                inspectedRow = nil
                inspectedCol = nil
            } else {
                inspectedRow = row
                inspectedCol = col
            }
        }
    }

    private func setInspection(row: Int, col: Int? = nil) {
        if inspectedRow != row || inspectedCol != col {
            inspectedRow = row
            inspectedCol = col
        }
    }

    private func clearInspection() {
        withAnimation(AppMotion.fade(reduceMotion: reduceMotion)) {
            inspectedRow = nil
            inspectedCol = nil
        }
    }

    private func stepInspection(delta: Int) {
        guard !chart.labels.isEmpty else { return }
        let current = inspectedRow ?? (delta > 0 ? -1 : chart.labels.count)
        let next = max(0, min(chart.labels.count - 1, current + delta))
        setInspection(row: next, col: chart.type == .heatmap ? (inspectedCol ?? 0) : nil)
    }
}

/// Tap to inspect plus hold-and-drag scrubbing. The hold is UIKit's own long press from iOS 18
/// on: there, a SwiftUI long press followed by a drag keeps the chat's `ScrollView` from
/// panning whenever a swipe starts on a chart, even as a simultaneous gesture.
private struct ChartScrubModifier: ViewModifier {
    static let holdDuration: TimeInterval = 0.22

    let onTap: (CGPoint) -> Void
    let onScrub: (CGPoint) -> Void

    func body(content: Content) -> some View {
        let tappable = content
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture().onEnded { value in
                    onTap(value.location)
                }
            )
        if #available(iOS 18.0, *) {
            tappable.gesture(ChartHoldGesture(onScrub: onScrub))
        } else {
            tappable.simultaneousGesture(
                LongPressGesture(minimumDuration: Self.holdDuration)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .onChanged { value in
                        if case .second(true, let drag?) = value {
                            onScrub(drag.location)
                        }
                    }
            )
        }
    }
}

/// A swipe moves the finger before the hold time is up, so the long press fails and the chat
/// scrolls. Once the hold is recognized it wins over the scroll view's pan, so scrubbing does
/// not move the chat.
@available(iOS 18.0, *)
private struct ChartHoldGesture: UIGestureRecognizerRepresentable {
    let onScrub: (CGPoint) -> Void

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = ChartScrubModifier.holdDuration
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        onScrub(context.converter.localLocation)
    }
}
