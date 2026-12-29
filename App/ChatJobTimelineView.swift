import HerdrKit
import SwiftUI

/// One background job's reports on a thin rail under its name, up to how it ended (owner 2026-12-29).
struct ChatJobTimelineView: View {
    let row: JobTimelineRow
    let foldOpen: Bool
    let onToggleFold: () -> Void
    let onOpenReport: (_ note: TranscriptNote, _ tsMs: UInt64, _ title: String) -> Void

    @Environment(\.chatTextScale) private var textScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum RailItem: Identifiable {
        case report(JobTimelineReport, isRunningDot: Bool, isLatest: Bool)
        case fold(count: Int)
        case end(JobTimelineReport, JobTimelineEndLine)

        var id: String {
            switch self {
            case .report(let report, _, _): return "r:\(report.id)"
            case .fold: return "fold"
            case .end(let report, _): return "e:\(report.id)"
            }
        }
    }

    private var wrapsText: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    private var longestTimeSample: String? {
        var longest: String?
        for report in row.reports {
            if let t = ChatNoteStyle.shortTime(report.tsMs), t.count > (longest?.count ?? 0) {
                longest = t
            }
        }
        if let end = row.end, let t = ChatNoteStyle.shortTime(end.tsMs), t.count > (longest?.count ?? 0) {
            longest = t
        }
        return longest
    }

    private var railItems: [RailItem] {
        let shown = JobTimeline.shownReports(for: row)
        let latestReportID = row.reports.last?.id
        let latestRowID = row.end?.id ?? latestReportID
        var items: [RailItem] = []

        func appendReport(_ report: JobTimelineReport) {
            let isLastReport = report.id == latestReportID
            items.append(.report(
                report,
                isRunningDot: row.running && isLastReport,
                isLatest: report.id == latestRowID
            ))
        }

        for report in shown.before { appendReport(report) }
        if !shown.folded.isEmpty {
            items.append(.fold(count: shown.folded.count))
            if foldOpen {
                for report in shown.folded { appendReport(report) }
            }
        }
        for report in shown.after { appendReport(report) }
        if let end = row.end {
            items.append(.end(end, JobTimeline.endLine(for: end.note)))
        }
        return items
    }

    var body: some View {
        let items = railItems
        let timeSample = longestTimeSample

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
                Text(row.name)
                    .font(Typography.app(14 * textScale, .semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(wrapsText ? nil : 1)
                    .truncationMode(.tail)
                if row.running, row.startMs > 0 {
                    TimelineView(.periodic(from: .now, by: 15)) { context in
                        let nowMs = UInt64(max(context.date.timeIntervalSince1970 * 1000, 0))
                        let since = JobTimeline.since(for: row, nowMs: nowMs)
                        if !since.isEmpty {
                            sinceText(since)
                        }
                    }
                } else {
                    let since = JobTimeline.since(for: row)
                    if !since.isEmpty {
                        sinceText(since)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.bottom, DesignTokens.Space.stackSmall)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    let isFirst = index == 0
                    let isLast = index == items.count - 1
                    railRow(item, isFirst: isFirst, isLast: isLast, timeSample: timeSample)
                }
            }
        }
        .padding(.bottom, DesignTokens.Space.stackSmall)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-timeline")
    }

    private func sinceText(_ since: String) -> some View {
        Text(since)
            .font(Typography.app(14 * textScale))
            .foregroundStyle(Palette.textDim)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func railRow(_ item: RailItem, isFirst: Bool, isLast: Bool, timeSample: String?) -> some View {
        switch item {
        case .report(let report, let isRunningDot, let isLatest):
            let text = JobTimeline.reportLine(for: report.note)
            let time = ChatNoteStyle.shortTime(report.tsMs)
            let spoken = time.map { "\($0), \(text)" } ?? text
            Button {
                onOpenReport(report.note, report.tsMs, row.name)
            } label: {
                railLine(
                    isFirst: isFirst,
                    isLast: isLast,
                    time: time,
                    timeSample: timeSample,
                    mark: {
                        if isRunningDot {
                            Circle()
                                .fill(Palette.working)
                                .frame(width: DesignTokens.Size.statusDot, height: DesignTokens.Size.statusDot)
                        } else {
                            Circle()
                                .fill(Palette.textFaint)
                                .frame(width: 5, height: 5)
                        }
                    },
                    content: {
                        Text(text)
                            .font(Typography.app(14 * textScale))
                            .foregroundStyle(isLatest ? Palette.text : Palette.textDim)
                            .lineLimit(wrapsText ? nil : 1)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: wrapsText)
                            .padding(.vertical, DesignTokens.Space.stackSmall)
                    }
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(spoken)
            .accessibilityHint("Opens the background job output")
            .accessibilityIdentifier("chat-timeline-report")

        case .fold(let count):
            let stateWord = foldOpen ? "expanded" : "collapsed"
            let label = "\(count) more reports"
            Button(action: onToggleFold) {
                railLine(
                    isFirst: isFirst,
                    isLast: isLast,
                    time: nil,
                    timeSample: timeSample,
                    mark: {
                        Circle()
                            .fill(Palette.textFaint)
                            .frame(width: 5, height: 5)
                    },
                    content: {
                        HStack(spacing: DesignTokens.Space.stackSmall) {
                            Text(label)
                                .font(Typography.app(14 * textScale))
                                .foregroundStyle(Palette.textDim)
                                .lineLimit(wrapsText ? nil : 1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Palette.textDim)
                                .rotationEffect(.degrees(foldOpen ? 180 : 0))
                                .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: foldOpen)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, DesignTokens.Space.stackSmall)
                    }
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(label), \(stateWord)")
            .accessibilityIdentifier("chat-timeline-more")

        case .end(let report, let endLine):
            let time = ChatNoteStyle.shortTime(report.tsMs)
            let spoken = time.map { "\($0), \(endLine.text)" } ?? endLine.text
            Button {
                onOpenReport(report.note, report.tsMs, endLine.sheetTitle)
            } label: {
                railLine(
                    isFirst: isFirst,
                    isLast: isLast,
                    time: time,
                    timeSample: timeSample,
                    mark: {
                        endMark(endLine.state)
                    },
                    content: {
                        Text(endLine.text)
                            .font(Typography.app(14 * textScale))
                            .foregroundStyle(Palette.text)
                            .lineLimit(wrapsText ? nil : 1)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: wrapsText)
                            .padding(.vertical, DesignTokens.Space.stackSmall)
                    }
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(spoken)
            .accessibilityHint("Opens the background job output")
            .accessibilityIdentifier("chat-timeline-report")
        }
    }

    @ViewBuilder
    private func endMark(_ state: AgentJobState) -> some View {
        switch state {
        case .finished:
            Image(systemName: "checkmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.text)
        case .failed:
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.text)
        case .ended:
            Image(systemName: "minus")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.text)
        }
    }

    private func railLine<Mark: View, Content: View>(
        isFirst: Bool,
        isLast: Bool,
        time: String?,
        timeSample: String?,
        @ViewBuilder mark: () -> Mark,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .center, spacing: DesignTokens.Space.stackMedium) {
            mark()
                .frame(width: 15, height: 15)
                .accessibilityHidden(true)
            if let timeSample {
                ZStack(alignment: .leading) {
                    Text(timeSample)
                        .font(Typography.app(14 * textScale))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                        .accessibilityHidden(true)
                    if let time {
                        Text(time)
                            .font(Typography.app(14 * textScale))
                            .foregroundStyle(Palette.textFaint)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            content()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .background(alignment: .leading) {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(isFirst ? Color.clear : Palette.hairline)
                    .frame(width: DesignTokens.Size.hairline)
                    .frame(maxHeight: .infinity)
                Color.clear.frame(height: 15)
                Rectangle()
                    .fill(isLast ? Color.clear : Palette.hairline)
                    .frame(width: DesignTokens.Size.hairline)
                    .frame(maxHeight: .infinity)
            }
            .frame(width: 15)
            .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }
}
