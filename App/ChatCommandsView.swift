import HerdrKit
import SwiftUI

/// omp's answer to a "/" command, shown in the chat. Kept on this device only: omp does not
/// write it into the conversation.
struct ChatCommandCard: Identifiable {
    enum State: Equatable {
        case running
        case answered(String)
        /// The command opened a window in the terminal.
        case window
        /// omp took it; no answer came in time.
        case sent
        /// The model or the thinking level changed: its name, and what follows it.
        case switched(name: String, when: String)
        /// omp got its login from this chat; the model once it is known.
        case signedIn(service: String, model: String?, canChange: Bool)
    }

    let id = UUID()
    let command: String
    /// The chat's rows when it ran: the card stays below the last of them.
    let after: Set<String>
    var state: State = .running
}

/// The "/" commands of one agent's chat: what the list above the message box shows, and the
/// answers. Lives on `ChatModel`, so both survive leaving the page.
@MainActor @Observable
final class ChatCommandsModel {
    enum Drawer: Equatable {
        case loading
        case failed
        case menu(AgentCommandMenu)
        /// Asks before running a command that stops the answer being written.
        case confirm(String)
    }

    /// A command that did not run: what to say, and whether its text belongs back in the box.
    struct Refusal {
        let note: String
        var restoresText = true
    }

    private(set) var cards: [ChatCommandCard] = []
    private(set) var asked: String?
    private var list: AgentCommandList?
    private var failed = false
    @ObservationIgnored private var loading = false
    /// The row the arrow keys reached; nil where the list starts.
    private var highlightID: String?
    /// The text the list was closed over; typing opens it again.
    private var closedText: String?

    func drawer(for text: String) -> Drawer? {
        if let asked { return .confirm(asked) }
        guard text != closedText, AgentCommandMenu.opens(for: text) else { return nil }
        guard let list else { return failed ? .failed : .loading }
        return AgentCommandMenu(text: text, list: list).map(Drawer.menu)
    }

    private func menu(for text: String) -> AgentCommandMenu? {
        guard case .menu(let menu) = drawer(for: text) else { return nil }
        return menu
    }

    func highlighted(for text: String) -> AgentCommandMenu.Row? {
        menu(for: text)?.highlighted(highlightID)
    }

    func move(_ step: Int, text: String) {
        highlightID = menu(for: text)?.moved(step, from: highlightID)
    }

    func ask(_ command: String) { asked = command }

    func close(over text: String) {
        asked = nil
        closedText = text
    }

    func textChanged() {
        highlightID = nil
        closedText = nil
        asked = nil
    }

    /// Reads the commands again; a list already known stays on screen meanwhile, and when the
    /// new one cannot be read.
    func load(client: HerdrClient, target: String) {
        guard !loading else { return }
        loading = true
        failed = false
        Task {
            if let fresh = try? await client.agentCommandsList(target: target) { list = fresh }
            failed = list == nil
            loading = false
        }
    }

    /// What sending `text` as it stands does; nil when it is an ordinary message.
    func submission(of text: String) -> AgentCommandMenu.Choice? {
        list.flatMap { AgentCommandMenu.submission(of: text, list: $0) }
    }

    func interrupts(_ command: String) -> Bool {
        self.command(of: command)?.interrupts == true
    }

    private func command(of line: String) -> AgentCommand? {
        list?.command(named: String(line.dropFirst().prefix { $0 != " " }))
    }

    /// Runs `command` and puts omp's answer in the chat, below `rows`.
    func run(_ command: String, client: HerdrClient, target: String, rows: [String],
             working: Bool) async -> Refusal? {
        let card = ChatCommandCard(command: command, after: Set(rows))
        cards.append(card)
        do {
            let answer = try await client.agentCommandsRun(target: target, command: command)
            if let current = answer.current { list?.current = current }
            guard let index = cards.firstIndex(where: { $0.id == card.id }) else { return nil }
            cards[index].state = state(of: answer, to: command, working: working)
            return nil
        } catch {
            cards.removeAll { $0.id == card.id }
            return Self.refusal(of: command, error)
        }
    }

    private func state(of answer: AgentCommandRun, to line: String, working: Bool) -> ChatCommandCard.State {
        let output = (answer.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch answer.status {
        case .window: return .window
        case .sent: return .sent
        case .done: break
        }
        let asked = String(line.drop { $0 != " " }.dropFirst())
        switch command(of: line)?.kind {
        case .models where answer.current?.model == asked || output.isEmpty:
            let name = list?.modelName(answer.current?.model ?? asked) ?? asked
            return .switched(name: name, when: working ? "takes over from the next step" : "answers from now on")
        case .thinking where answer.current?.thinking == asked || output.isEmpty:
            let name = AgentCommandList.levelName(answer.current?.thinking ?? asked)
            return .switched(name: name, when: working ? "thinking from the next step" : "thinking from now on")
        default:
            return .answered(output.isEmpty ? "Done" : output)
        }
    }

    private static func refusal(of command: String, _ error: Error) -> Refusal {
        guard let error = error as? APIError else {
            return Refusal(note: "The connection dropped. Check the terminal to see if \(command) ran.",
                           restoresText: false)
        }
        if error.code == "agent_not_ready" {
            return Refusal(note: "omp has a question, a window or a draft open. Nothing was run.")
        }
        return Refusal(note: "Couldn't run \(command): \(error.message)")
    }

    /// The quiet line after a sign-in. `client` reads the model it answers with, on a machine
    /// that can also change it.
    func noteSignedIn(to service: String, rows: [String], client: HerdrClient?, target: String) async {
        let card = ChatCommandCard(command: "", after: Set(rows),
                                   state: .signedIn(service: service, model: nil, canChange: client != nil))
        cards.append(card)
        guard let client, let fresh = try? await client.agentCommandsList(target: target) else { return }
        list = fresh
        guard let model = fresh.modelName(fresh.current.model),
              let index = cards.firstIndex(where: { $0.id == card.id }) else { return }
        cards[index].state = .signedIn(service: service, model: model, canChange: true)
    }

    /// The cards by the row they stand below; "" for those whose rows are all gone.
    func cards(below rows: [String]) -> [String: [ChatCommandCard]] {
        guard !cards.isEmpty else { return [:] }
        return Dictionary(grouping: cards) { card in rows.last(where: card.after.contains) ?? "" }
    }
}

// MARK: - The list above the message box

/// The list that opens above the message box while its text starts with "/". Draws nothing else.
struct ChatCommandsDrawer: View {
    let model: ChatCommandsModel
    let text: String
    let offered: Bool
    /// The text became a command: the list is about to open.
    let onOpen: () -> Void
    let onChoose: (AgentCommandMenu.Choice) -> Void
    let onBack: () -> Void
    let onConfirm: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.composerEditorRoom) private var room

    /// Six rows on the phone, eight on the iPad, and never more than the chat above the box.
    private var maxHeight: CGFloat {
        let rows: CGFloat = sizeClass == .regular ? 8 : 6
        let wanted = (rows + 1) * 44 * max(1, Typography.scale)
        return room > 0 ? min(wanted, room - DesignTokens.Space.stackMedium) : wanted
    }

    var body: some View {
        let drawer = offered ? model.drawer(for: text) : nil
        ZStack(alignment: .bottom) {
            if let drawer {
                card(drawer)
                    .padding(.horizontal, 12)
                    .frame(height: max(0, maxHeight), alignment: .bottom)
                    // 8 pt above the box, whose own 4 pt top padding is part of the gap.
                    .padding(.bottom, 4)
                    .transition(AppMotion.popoverTransition(reduceMotion: reduceMotion))
            }
        }
        // No height of its own: the card stands on the top edge of the bar it overlays.
        .frame(maxWidth: .infinity)
        .frame(height: 0, alignment: .bottom)
        .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: drawer != nil)
        .onChange(of: text) { _, _ in model.textChanged() }
        .onChange(of: offered && AgentCommandMenu.opens(for: text), initial: true) { _, opens in
            if opens { onOpen() }
        }
    }

    private func card(_ drawer: ChatCommandsModel.Drawer) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.group, style: .continuous)
        return content(drawer)
            .padding(DesignTokens.Space.stackSmall)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: shape)
            .overlay {
                shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat-commands")
            .background(alignment: .bottom) { edgeProbe("chat-commands-bottom") }
    }

    @ViewBuilder
    private func content(_ drawer: ChatCommandsModel.Drawer) -> some View {
        switch drawer {
        case .loading:
            HStack(spacing: 10) {
                Spinner()
                line("Loading commands…")
            }
            .padding(.leading, 10)
        case .failed:
            line("Commands can't be read right now").padding(.leading, 10)
        case .confirm(let command):
            ChatCommandQuestion(command: command, onConfirm: { onConfirm(command) },
                                onCancel: { model.close(over: text) })
        case .menu(let menu):
            ChatCommandMenuView(menu: menu, highlightedID: model.highlighted(for: text)?.id,
                                onChoose: onChoose, onBack: onBack)
        }
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(Typography.app(14))
            .foregroundStyle(Palette.textDim)
            .frame(minHeight: 44)
    }
}

private struct ChatCommandMenuView: View {
    let menu: AgentCommandMenu
    let highlightedID: String?
    let onChoose: (AgentCommandMenu.Choice) -> Void
    let onBack: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title = menu.title { crumb(title) }
            if let notice = menu.notice {
                Text(notice)
                    .font(Typography.app(14))
                    .foregroundStyle(Palette.textDim)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
            } else if menu.style == .levels {
                levels
            } else if !menu.rows.isEmpty {
                // Scrolls only when the rows do not fit.
                ViewThatFits(in: .vertical) {
                    rows
                    scrollingRows
                }
            }
        }
    }

    private func crumb(_ title: String) -> some View {
        HStack(spacing: 10) {
            Button(action: onBack) {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    Image(systemName: "chevron.left").font(.system(size: 13 * Typography.scale, weight: .semibold))
                        .foregroundStyle(Palette.textDim)
                    Text(title).font(Typography.app(15, .semibold)).foregroundStyle(Palette.text)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Back to all commands")
            .accessibilityIdentifier("chat-commands-back")
            Spacer(minLength: 0)
            Text(menu.subtitle)
                .font(Typography.app(14))
                .foregroundStyle(Palette.textDim)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(menu.rows) { row in
                ChatCommandRow(row: row, isModel: menu.style == .models, highlighted: row.id == highlightedID) {
                    onChoose(row.choice)
                }
                .id(row.id)
            }
        }
    }

    private var scrollingRows: some View {
        ScrollViewReader { proxy in
            ScrollView { rows }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: highlightedID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
        }
    }

    private var levels: some View {
        WrappingRow(spacing: DesignTokens.Space.stackMedium) {
            ForEach(menu.rows) { row in
                Button { onChoose(row.choice) } label: {
                    Text(row.title)
                }
                .buttonStyle(CapsuleChoiceStyle(filled: row.isCurrent,
                                                ringed: row.id == highlightedID && !row.isCurrent))
                .accessibilityAddTraits(row.isCurrent ? .isSelected : [])
                .accessibilityIdentifier("chat-command-row-\(row.id)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, DesignTokens.Space.stackMedium)
    }
}

private struct ChatCommandRow: View {
    let row: AgentCommandMenu.Row
    let isModel: Bool
    let highlighted: Bool
    let action: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                label
                Spacer(minLength: 0)
                if let value = row.value {
                    Text(value).font(Typography.app(14)).foregroundStyle(Palette.textDim)
                        .lineLimit(1).layoutPriority(1)
                }
                if row.isCurrent {
                    Image("ComposerCheck").resizable().renderingMode(.template).scaledToFit()
                        .frame(width: DesignTokens.Size.check, height: DesignTokens.Size.check)
                        .foregroundStyle(Palette.text)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: isModel && sizeClass != .regular ? 48 : 44)
            .background(highlighted ? Palette.surfaceRaised : .clear,
                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.selection, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel([row.title, row.detail].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityValue(row.value ?? "")
        .accessibilityAddTraits(row.isCurrent ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("chat-command-row-\(row.id)")
    }

    @ViewBuilder
    private var label: some View {
        if isModel, sizeClass != .regular {
            VStack(alignment: .leading, spacing: 0) {
                title
                detail(size: 13)
            }
        } else {
            title.layoutPriority(1)
            detail(size: 14)
        }
    }

    private var title: some View {
        Text(row.title).font(Typography.app(15, .medium)).foregroundStyle(Palette.text).lineLimit(1)
    }

    @ViewBuilder
    private func detail(size: CGFloat) -> some View {
        if !row.detail.isEmpty {
            Text(row.detail).font(Typography.app(size)).foregroundStyle(Palette.textDim).lineLimit(1)
        }
    }
}

private struct ChatCommandQuestion: View {
    let command: String
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("This stops the answer omp is writing.")
                .font(Typography.app(15))
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: DesignTokens.Space.stackMedium) {
                Button(action: onConfirm) {
                    Text("Run \(command)").lineLimit(1)
                }
                .buttonStyle(CapsuleChoiceStyle(filled: true))
                .accessibilityIdentifier("chat-command-confirm")
                Button("Cancel", action: onCancel)
                    .buttonStyle(CapsuleChoiceStyle())
                    .accessibilityIdentifier("chat-command-cancel")
            }
        }
        .padding(10)
    }
}

/// A capsule to choose with: raised, or filled in the text colour for the current or main one.
private struct CapsuleChoiceStyle: ButtonStyle {
    var filled = false
    /// The arrow keys' place.
    var ringed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Typography.app(14, .medium))
            .foregroundStyle(filled ? Palette.ground : Palette.text)
            .padding(.horizontal, 14)
            .frame(minHeight: 34)
            .background(filled ? Palette.text : Palette.surfaceRaised, in: Capsule())
            .overlay {
                if ringed { Capsule().strokeBorder(Palette.brand, lineWidth: DesignTokens.Size.hairline) }
            }
            // 44 pt to the finger.
            .contentShape(Rectangle().inset(by: -5))
            .opacity(configuration.isPressed ? 0.86 : 1)
            .animation(AppMotion.press(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

/// Its views from the left, each at its own width, wrapped onto as many lines as they need.
private struct WrappingRow: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(width: proposal.width ?? .infinity, subviews: subviews)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var origin = CGPoint.zero
        var lineHeight: CGFloat = 0
        return subviews.map { subview in
            let size = subview.sizeThatFits(.unspecified)
            if origin.x > 0, origin.x + size.width > width {
                origin = CGPoint(x: 0, y: origin.y + lineHeight + spacing)
                lineHeight = 0
            }
            defer {
                origin.x += size.width + spacing
                lineHeight = max(lineHeight, size.height)
            }
            return CGRect(origin: origin, size: size)
        }
    }
}

/// Over the chat while the list is open: a tap closes the list and does nothing else. Reads the
/// draft in a body of its own, so typing does not redraw the page.
struct ChatCommandsOutsideTap: View {
    let model: ChatCommandsModel
    let draft: ComposerDraftText
    let offered: Bool

    var body: some View {
        if offered, model.drawer(for: draft.text) != nil {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { model.close(over: draft.text) }
                .accessibilityElement()
                .accessibilityLabel("Close commands")
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("chat-commands-outside")
        }
    }
}

// MARK: - The answers in the chat

/// The answers that stand below one row of the chat.
struct ChatCommandCards: View {
    let cards: [ChatCommandCard]
    let onOpenTerminal: () -> Void
    let onChangeModel: () -> Void

    var body: some View {
        ForEach(cards) { card in
            ChatCommandCardView(card: card, onOpenTerminal: onOpenTerminal, onChangeModel: onChangeModel)
                .transition(.opacity)
        }
    }
}

private struct ChatCommandCardView: View {
    let card: ChatCommandCard
    let onOpenTerminal: () -> Void
    let onChangeModel: () -> Void
    @Environment(\.chatTextScale) private var textScale

    var body: some View {
        switch card.state {
        case .switched(let name, let when): switched(name, when)
        case .signedIn(let service, let model, let canChange): signedIn(service, model, canChange)
        default: answer
        }
    }

    private func signedIn(_ service: String, _ model: String?, _ canChange: Bool) -> some View {
        let line = "Signed in to \(service)" + (model.map { ", using \($0)" } ?? "")
        return HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
            Image(systemName: "checkmark")
                .font(.system(size: 12 * Typography.scale * textScale, weight: .semibold))
                .foregroundStyle(ChatStyle.ok)
                .accessibilityHidden(true)
            Text(line)
                .font(Typography.app(14 * textScale))
                .foregroundStyle(Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("chat-signed-in")
            if canChange {
                Button("Change", action: onChangeModel)
                    .font(Typography.app(14 * textScale, .medium))
                    .foregroundStyle(Palette.text)
                    .buttonStyle(.plain)
                    .contentShape(Rectangle().inset(by: -13))
                    .accessibilityLabel("Change the model")
                    .accessibilityIdentifier("chat-signed-in-change")
            }
        }
    }

    private func switched(_ name: String, _ when: String) -> some View {
        let bold = Text(name).font(Typography.app(14 * textScale, .medium)).foregroundStyle(Palette.text)
        let rest = Text(" " + when).font(Typography.app(14 * textScale)).foregroundStyle(Palette.textDim)
        return HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
            Image(systemName: "checkmark")
                .font(.system(size: 12 * Typography.scale * textScale, weight: .semibold))
                .foregroundStyle(Palette.textDim)
                .accessibilityHidden(true)
            Text("\(bold)\(rest)").fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat-command-switched")
    }

    private var answer: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
            result
            Text(card.command)
                .font(Typography.app(13 * textScale))
                .foregroundStyle(Palette.textDim)
            if card.state == .window {
                Button(action: onOpenTerminal) {
                    Label("Open in Terminal", systemImage: "terminal")
                }
                .buttonStyle(CapsuleChoiceStyle())
                .padding(.top, 9)
                .accessibilityIdentifier("chat-command-open-terminal")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Palette.surface, in: shape)
        .overlay {
            shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline).allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-command-card")
    }

    @ViewBuilder
    private var result: some View {
        switch card.state {
        case .running: Spinner(label: "Running")
        case .answered(let output): words(output).textSelection(.enabled)
        case .window: words("This one only works in the terminal.")
        case .sent: words("Sent to omp")
        case .switched, .signedIn: EmptyView()
        }
    }

    private func words(_ text: String) -> some View {
        Text(text)
            .font(Typography.app(15 * textScale))
            .lineSpacing(3 * textScale)
            .foregroundStyle(Palette.text)
            .fixedSize(horizontal: false, vertical: true)
    }
}
