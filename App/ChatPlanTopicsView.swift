import HerdrKit
import SwiftUI

/// The to-do by topic: each topic with how much of it is left, only the one the agent works on
/// open; what is finished stays behind a line (owner 2026-12-30).
struct ChatPlanTopicsView: View {
    let items: [TranscriptPlanItem]
    let expanded: Set<String>
    let onSetOpen: (_ key: String, _ open: Bool) -> Void

    @Environment(\.chatTextScale) private var textScale
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let markSize: CGFloat = 14

    var body: some View {
        let topics = PlanTopics.topics(items)
        let going = topics.filter { !$0.left.isEmpty }
        let finished = topics.filter(\.left.isEmpty)
        VStack(alignment: .leading, spacing: 0) {
            if going.isEmpty {
                Text(items.count == 1 ? "The task is done" : "All \(items.count) tasks done")
                    .font(Typography.app(15 * textScale, .medium)).foregroundStyle(Palette.text)
                    .padding(.vertical, DesignTokens.Space.stackMedium)
                    .accessibilityIdentifier("chat-plan-all")
            }
            ForEach(going, id: \.name) { topic in
                if topic.name != going.first?.name { line }
                section(topic, only: topics.count == 1)
            }
            if !finished.isEmpty {
                line
                fold("finished", going.isEmpty ? "Show them"
                     : "\(finished.count) finished \(finished.count == 1 ? "topic" : "topics")") {
                    ForEach(finished, id: \.name) { topic in
                        if !topic.name.isEmpty {
                            Text(topic.name)
                                .font(Typography.app(13 * textScale, .medium)).foregroundStyle(Palette.textFaint)
                                .padding(.top, DesignTokens.Space.stackMedium)
                        }
                        ForEach(topic.done, id: \.self) { task(items[$0]) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DesignTokens.Space.stackLarge)
        .padding(.vertical, DesignTokens.Space.stackSmall)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.card).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
            .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-plan")
    }

    private var line: some View {
        Rectangle().fill(Palette.hairline).frame(height: DesignTokens.Size.hairline)
    }

    @ViewBuilder
    private func section(_ topic: PlanTopic, only: Bool) -> some View {
        // Tasks without a topic need no line of their own unless topics stand beside them.
        if only, topic.name.isEmpty {
            tasks(topic)
        } else {
            let key = "topic/\(topic.name)"
            let name = topic.name.isEmpty ? "Other" : topic.name
            let open = PlanTopics.isOpen(key, usually: topic.current, in: expanded)
            Button { onSetOpen(key, !open) } label: {
                HStack(spacing: DesignTokens.Space.stackMedium) {
                    ChatFoldChevron(open: open)
                    Text(name)
                        .font(Typography.app(15 * textScale, open ? .semibold : .medium))
                        .foregroundStyle(open ? Palette.text : Palette.textDim)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    bar(topic.share)
                    Text("\(topic.left.count) left")
                        .font(Typography.app(13 * textScale)).monospacedDigit()
                        .foregroundStyle(Palette.textDim)
                        .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                        .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: topic.left.count)
                        .fixedSize()
                        .frame(minWidth: 46, alignment: .trailing)
                }
                .padding(.vertical, DesignTokens.Space.stackSmall)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(name), \(topic.left.count) of \(topic.left.count + topic.done.count) left")
            .accessibilityValue(open ? "Open" : "Closed")
            .accessibilityHint(open ? "Hides its tasks" : "Shows its tasks")
            .accessibilityIdentifier("chat-plan-topic")
            if open {
                tasks(topic)
                    .padding(.leading, ChatFoldChevron.width + DesignTokens.Space.stackMedium)
                    .padding(.bottom, DesignTokens.Space.stackMedium)
                    .transition(AppMotion.opacityTransition)
            }
        }
    }

    private func tasks(_ topic: PlanTopic) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(topic.left, id: \.self) { task(items[$0]) }
            if !topic.done.isEmpty {
                fold("done/\(topic.name)", "\(topic.done.count) done", indent: Self.markSize + DesignTokens.Space.stackMedium) {
                    ForEach(topic.done, id: \.self) { task(items[$0]) }
                }
            }
        }
    }

    /// A line that shows what is finished.
    private func fold<Rows: View>(_ key: String, _ text: String, indent: CGFloat = 0,
                                  @ViewBuilder rows: () -> Rows) -> some View {
        let open = PlanTopics.isOpen(key, in: expanded)
        return VStack(alignment: .leading, spacing: 0) {
            Button { onSetOpen(key, !open) } label: {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    Text(text).font(Typography.app(14 * textScale)).foregroundStyle(Palette.textDim)
                    ChatFoldChevron(open: open)
                }
                .padding(.leading, indent)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // The press keeps its 44 points; the line itself stands closer to the ones around it.
            .padding(.vertical, -DesignTokens.Space.stackSmall)
            .accessibilityLabel(text)
            .accessibilityValue(open ? "Open" : "Closed")
            .accessibilityIdentifier("chat-plan-more")
            if open { rows().transition(AppMotion.opacityTransition) }
        }
    }

    private func bar(_ share: Double) -> some View {
        let width: CGFloat = sizeClass == .regular ? 96 : 64
        return Capsule().fill(Palette.surfaceRaised)
            .overlay(alignment: .leading) {
                Capsule().fill(Palette.brand).frame(width: width * share)
                    .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: share)
            }
            .clipShape(Capsule())
            .frame(width: width, height: 4)
            .accessibilityHidden(true)
    }

    private func task(_ item: TranscriptPlanItem) -> some View {
        let current = item.status == .inProgress
        let size = 15 * textScale
        return HStack(alignment: .top, spacing: DesignTokens.Space.stackMedium) {
            mark(item)
                .frame(width: Self.markSize, height: Self.markSize)
                .frame(height: size * 1.34)
            Text(item.text)
                .font(Typography.app(size, current ? .medium : .regular))
                .foregroundStyle(current ? Palette.text : Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, DesignTokens.Space.stackSmall)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityValue(item.done ? "Done" : current ? "In progress" : item.status == .blocked ? "Blocked" : "Pending")
    }

    /// An empty ring is still to do, a filled one in progress, one with a line blocked, a tick done.
    @ViewBuilder
    private func mark(_ item: TranscriptPlanItem) -> some View {
        if item.done {
            Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.textFaint)
        } else if item.status == .inProgress {
            Circle().strokeBorder(Palette.working, lineWidth: 4)
        } else {
            Circle().strokeBorder(Palette.textFaint, lineWidth: 1.5)
                .overlay { if item.status == .blocked { Capsule().fill(Palette.textDim).frame(width: 6, height: 1.5) } }
        }
    }
}
