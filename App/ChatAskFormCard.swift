import HerdrKit
import SwiftUI
import UIKit

// omp's HTML-form `ask` (omp ≥ 18.18.3) in the chat: proposal B, the stepper (owner pick
// 2026-11-10). One field per step, then a review with Submit, answered through herdr's
// `agent.answer_form`. Older `questions[]` asks keep `ChatAskCard`.

// MARK: - The draft

/// A pending form's answers in progress (`AskFormSelections`) and the step on screen.
/// `ChatModel` keeps one per ask id while the ask is pending, so a card that scrolls out of
/// the drawn window, or a chat left for the Terminal and back, finds the selections and the
/// step where they were.
@MainActor
final class AskFormDraft: ObservableObject {
    @Published private(set) var selections: AskFormSelections
    /// `0..<fields.count`: that field; `fields.count`: the review.
    @Published var step = 0
    /// The step was opened from the review: answering it goes back there.
    @Published var editingFromReview = false
    /// What herdr refused (`ask_form_invalid`), by field name.
    @Published var errors: [String: String] = [:]

    init(form: AskForm) {
        selections = AskFormSelections(form: form)
    }

    var form: AskForm { selections.form }
    var fields: [AskFormField] { form.fields }
    var reviewStep: Int { fields.count }
    var isReviewing: Bool { step >= reviewStep }
    var currentField: AskFormField? { fields.indices.contains(step) ? fields[step] : nil }

    func state(_ field: AskFormField) -> AskFormSelections.FieldState { selections.state(field) }
    func isChanged(_ field: AskFormField) -> Bool { selections.isChanged(field) }
    func isComplete(_ field: AskFormField) -> Bool { selections.isComplete(field) }
    var isComplete: Bool { selections.isComplete }
    func answerText(_ field: AskFormField) -> String { selections.answerText(field) }
    var values: [String: AskFormValue] { selections.values }
    var localAnswers: [AskFormAnswer] { selections.answers }

    func choose(_ value: String, in field: AskFormField) { mutate(field) { $0.choose(value, in: field) } }
    func chooseOther(in field: AskFormField) { mutate(field) { $0.chooseOther(in: field) } }
    func setOther(_ text: String, in field: AskFormField) { mutate(field) { $0.setOther(text, in: field) } }
    func setText(_ text: String, in field: AskFormField) { mutate(field) { $0.setText(text, in: field) } }

    private func mutate(_ field: AskFormField, _ change: (inout AskFormSelections) -> Void) {
        change(&selections)
        errors[field.name] = nil
    }

    /// The next step: the review when this one was opened from it, else the next field.
    func advance() {
        if let field = currentField { selections.dropEmptyOther(in: field) }
        if editingFromReview {
            step = reviewStep
            editingFromReview = false
        } else {
            step = min(step + 1, reviewStep)
        }
    }

    func back() {
        if let field = currentField { selections.dropEmptyOther(in: field) }
        editingFromReview = false
        step = max(step - 1, 0)
    }

    func edit(_ index: Int) {
        step = index
        editingFromReview = true
    }

    /// herdr refused a value: its step shows why. False when the message names no field.
    func reject(field name: String?, reason: String) -> Bool {
        guard let name, let index = fields.firstIndex(where: { $0.name == name }) else { return false }
        errors[name] = reason
        editingFromReview = true
        step = index
        return true
    }
}

// MARK: - The card

/// One form ask in the chat, by state: open (the stepper, or its read-only form), answered
/// (the numbered summary of omp's answers), timed out or cancelled (one compact line).
struct ChatAskFormCard: View {
    let ask: TranscriptAsk
    let form: AskForm
    let pending: TranscriptPendingAsk?
    let viewer: ChatViewer
    /// The server's `ask_form`; nil until its ping answered.
    let formsSupported: Bool?
    /// The pending form's draft (nil once settled).
    let draft: AskFormDraft?
    let answering: Bool
    let problem: ChatAnswerProblem?
    let answersRefused: Bool
    /// Not a subagent's read-only transcript.
    let canAnswerHere: Bool
    let onSubmit: () -> Void
    let onOpenTerminal: () -> Void
    /// Dismiss the pending form (`agent.dismiss_ask`); nil when herdr says this caller can't
    /// (`pending_ask.dismissable`).
    let onDismiss: (() -> Void)?
    /// The review opened: the card's frame in window coordinates, for the chat to show its top.
    let onReviewOpened: (CGRect) -> Void
    /// The open review laid out again (its frame, as above): the chat keeps its top in view
    /// until the reader moves it.
    let onReviewLaidOut: (CGRect) -> Void

    @Environment(\.chatTextScale) private var textScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum CardPhase: Equatable {
        case ended, answered, sent, open
    }

    private var cardPhase: CardPhase {
        if ask.formStatus == .timedOut || ask.formStatus == .cancelled { return .ended }
        if ask.formAnswer != nil || ask.formStatus == .answered || ask.answer != nil { return .answered }
        if ask.sentFormAnswer != nil { return .sent }
        if ask.formStatus != nil { return .ended }
        if pending != nil, draft != nil { return .open }
        return .ended
    }

    var body: some View {
        ZStack {
            if ask.formStatus == .timedOut || ask.formStatus == .cancelled {
                ended(ask.formStatus)
                    .transition(AppMotion.opacityTransition)
            } else if ask.formAnswer != nil || ask.formStatus == .answered || ask.answer != nil {
                answered
                    .transition(AppMotion.opacityTransition)
            } else if let sent = ask.sentFormAnswer {
                sentState(sent)
                    .transition(AppMotion.opacityTransition)
            } else if let status = ask.formStatus {
                ended(status)
                    .transition(AppMotion.opacityTransition)
            } else if pending != nil, let draft {
                AskFormStepper(draft: draft, mode: mode, answering: answering, problem: problem,
                               onSubmit: onSubmit, onOpenTerminal: onOpenTerminal,
                               onDismiss: pending?.dismissable == true && canAnswerHere ? onDismiss : nil,
                               onReviewOpened: onReviewOpened, onReviewLaidOut: onReviewLaidOut)
                    .transition(AppMotion.opacityTransition)
            } else {
                ended(nil)
                    .transition(AppMotion.opacityTransition)
            }
        }
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: cardPhase)
        .onChange(of: cardPhase) { _, new in
            if new == .answered || new == .sent { AppHaptics.notification(.success) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-ask-form")
    }

    private var mode: AskFormStepper.Mode {
        let answerable = canAnswerHere && formsSupported == true && pending?.formAnswerable == true
            && form.isFillable && !(viewer.isGuest && answersRefused)
        if answerable { return .answer }
        // The capability is not known yet: nothing that may vanish a moment later.
        if formsSupported == nil || !canAnswerHere { return .browse(offersTerminal: false) }
        if case .guest(_, let owner) = viewer {
            // Only the host's own word hands the question to the owner: a `guest_forbidden`
            // from `agent.answer_form`. A form the chat cannot answer (a host whose guest
            // ping leaves out `ask_form`, a field herdr cannot drive) goes to the Terminal's
            // menu keys (herdrup#714).
            return answersRefused ? .waiting(owner: owner) : .needsTerminal
        }
        return .browse(offersTerminal: true)
    }

    /// Who answered, as `ChatAskCard` credits it.
    private var answeredBy: String {
        switch viewer {
        case .owner: return "You answered"
        case .guest(_, let owner): return answersRefused ? "\(owner) answered" : "Answered"
        }
    }

    private var endedHeading: String? {
        if let intro = form.intro?.trimmingCharacters(in: .whitespacesAndNewlines), !intro.isEmpty {
            return intro
        }
        if let title = form.fields.first?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return nil
    }

    private var answered: some View {
        let summary = form.answeredSummary(answers: ask.formAnswer, fallbackLines: ask.answer)
        return VStack(alignment: .leading, spacing: 0) {
            if let heading = summary.heading {
                Text(heading).font(Typography.app(14 * textScale, .medium)).foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 6)
            }
            HStack(spacing: 7) {
                AskFormIcon.check.view(size: 13, weight: 3).foregroundStyle(ChatStyle.ok)
                Text("\(answeredBy) \(summary.rows.count) of \(max(form.fields.count, summary.rows.count))")
                    .font(Typography.app(14.5 * textScale)).foregroundStyle(Palette.textDim)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat-ask-form-answered")
            ForEach(Array(summary.rows.enumerated()), id: \.offset) { index, row in
                summaryRow(row, dimmed: false)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("chat-ask-form-answer-\(index)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(AskFormStyle.card)
    }

    /// Sent from here, not confirmed yet (`sent_unconfirmed`): what was sent, dimmed, until
    /// the transcript's `form_answer` replaces it.
    private func sentState(_ sent: [AskFormAnswer]) -> some View {
        let summary = form.answeredSummary(answers: sent)
        return VStack(alignment: .leading, spacing: 0) {
            if let heading = summary.heading {
                Text(heading).font(Typography.app(14 * textScale, .medium)).foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 6)
            }
            HStack(spacing: 7) {
                AskFormIcon.chevronRight.view(size: 13).foregroundStyle(Palette.textDim)
                Text("Sent · waiting for the agent to record it").font(Typography.app(14.5 * textScale))
                    .foregroundStyle(Palette.textDim)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat-ask-form-sent")
            ForEach(Array(summary.rows.enumerated()), id: \.offset) { _, row in
                summaryRow(row, dimmed: true)
                    .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(AskFormStyle.card)
    }

    private func summaryRow(_ row: AskFormSummary.Row, dimmed: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(row.number)").font(Typography.machine(12 * textScale)).foregroundStyle(Palette.textFaint)
                .fixedSize()
                .frame(minWidth: 10 * textScale, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                if let question = row.question {
                    Text(question)
                        .font(Typography.app(13 * textScale))
                        .foregroundStyle(dimmed ? Palette.textFaint : Palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(row.answer)
                    .font(Typography.app(14.5 * textScale, .medium))
                    .foregroundStyle(dimmed ? Palette.textDim : Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, row.question != nil ? 8 : 6)
    }

    /// Timed out, cancelled, or no longer pending without an answer: one compact line.
    private func ended(_ status: AskFormStatus?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let heading = endedHeading {
                Text(heading).font(Typography.app(14 * textScale, .medium)).foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // herdr's schema: on a timeout omp submitted the defaults.
            Text(status == .timedOut ? "Timed out · recommendations used" : status == .cancelled ? "Cancelled" : "Not answered")
                .font(Typography.app(13 * textScale)).foregroundStyle(Palette.textFaint)
                .accessibilityIdentifier("chat-ask-form-ended")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(AskFormStyle.card)
    }
}

/// The stepper's frame in window coordinates, kept by reference so following it through a
/// scroll never redraws the card.
@MainActor
private final class AskFormCardFrame {
    var rect = CGRect.zero
}

// MARK: - The stepper

struct AskFormStepper: View {
    enum Mode: Equatable {
        /// The person answers here.
        case answer
        /// Read-only steps (a server without `ask_form`, or controls herdr cannot drive);
        /// the Terminal answers.
        case browse(offersTerminal: Bool)
        /// A guest whose chat cannot answer this form: its keys are in the Terminal.
        case needsTerminal
        /// A guest whose host refused their answer: the owner will.
        case waiting(owner: String)
    }

    @ObservedObject var draft: AskFormDraft
    let mode: Mode
    let answering: Bool
    let problem: ChatAnswerProblem?
    let onSubmit: () -> Void
    let onOpenTerminal: () -> Void
    let onDismiss: (() -> Void)?
    let onReviewOpened: (CGRect) -> Void
    let onReviewLaidOut: (CGRect) -> Void

    @Environment(\.chatTextScale) private var textScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var cardFrame = AskFormCardFrame()

    private var interactive: Bool { mode == .answer && !answering }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if draft.isReviewing, mode == .answer {
                reviewHeader
                review
            } else if let field = draft.currentField ?? draft.fields.last {
                fieldStep(field)
            }
            footer
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: draft.step)
        .onChange(of: draft.step) { _, _ in AppHaptics.selection() }
        // Layout drives the review's reveal: each frame the open review is laid out at (the
        // step's change, the chat's follow to its tail) goes to the chat, which keeps the
        // card's top in view until the reader moves it (`ChatFormReveal`).
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
            cardFrame.rect = rect
            if draft.isReviewing, mode == .answer { onReviewLaidOut(rect) }
        }
        .onChange(of: draft.isReviewing) { _, reviewing in
            guard reviewing, mode == .answer else { return }
            onReviewOpened(cardFrame.rect)
        }
    }

    // MARK: Header

    private var reviewHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackLarge) {
            Text("Check your answers")
                .font(Typography.app(15 * textScale, .semibold))
                .foregroundStyle(Palette.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Review")
                .font(Typography.machine(12 * textScale))
                .foregroundStyle(Palette.textFaint)
                .monospacedDigit()
                .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                .accessibilityIdentifier("chat-ask-form-step")
        }
        .padding(.bottom, DesignTokens.Space.stackMedium)
    }

    private func fieldHeader(_ field: AskFormField) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackLarge) {
            VStack(alignment: .leading, spacing: 3) {
                Text(field.title ?? field.name)
                    .font(Typography.app(15 * textScale, .semibold))
                    .foregroundStyle(Palette.text)
                    .lineSpacing(0.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-ask-form-title")
                if field.description != nil || field.descriptionMarkdown != nil {
                    context(markdown: field.descriptionMarkdown, plain: field.description, size: 13)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text("\(min(draft.step, draft.fields.count - 1) + 1) of \(draft.fields.count)")
                .font(Typography.machine(12 * textScale))
                .foregroundStyle(Palette.textFaint)
                .monospacedDigit()
                .fixedSize()
                .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                .accessibilityIdentifier("chat-ask-form-step")
        }
        .padding(.bottom, DesignTokens.Space.stackMedium)
    }

    private static func optionLetter(_ index: Int) -> String {
        guard index >= 0, index < 26, let scalar = UnicodeScalar(65 + index) else {
            return "\(index + 1)"
        }
        return String(scalar)
    }

    // MARK: A field

    @ViewBuilder
    private func fieldStep(_ field: AskFormField) -> some View {
        if draft.step == 0, draft.form.intro != nil || draft.form.introMarkdown != nil {
            context(markdown: draft.form.introMarkdown, plain: draft.form.intro, size: 14)
                .padding(.bottom, DesignTokens.Space.stackMedium)
        }
        fieldHeader(field)
        switch field.kind {
        case .choice:
            let hasOther = field.other && !field.select
            let selectedValues = mode == .answer ? draft.state(field).options : []
            VStack(spacing: 0) {
                Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
                ForEach(Array(field.options.enumerated()), id: \.offset) { index, option in
                    let isSelected = selectedValues.contains(option.value)
                    let prevSelected = index > 0 && selectedValues.contains(field.options[index - 1].value)
                    if index > 0 {
                        Rectangle()
                            .fill(isSelected || prevSelected ? .clear : Palette.hairlineQuiet)
                            .frame(height: DesignTokens.Size.hairline)
                    }
                    optionRow(option, index: index, in: field)
                }
                if hasOther {
                    let prevSelected = field.options.last.map { selectedValues.contains($0.value) } ?? false
                    if !field.options.isEmpty {
                        Rectangle()
                            .fill(prevSelected ? .clear : Palette.hairlineQuiet)
                            .frame(height: DesignTokens.Size.hairline)
                    }
                    otherRow(field)
                }
                Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
            }
        case .text:
            textInput(field)
                .padding(.top, 2)
        case .unknown:
            EmptyView()
        }
        if let error = draft.errors[field.name] {
            FieldErrorLine(error, textScale: textScale)
                .padding(.top, DesignTokens.Space.stackMedium)
                .accessibilityIdentifier("chat-ask-form-error")
        }
    }

    /// The form's context: herdr's Markdown when it sends it (a table stays a table, a bold
    /// label stays bold), else the plain text older servers send.
    @ViewBuilder
    private func context(markdown: String?, plain: String?, size: CGFloat) -> some View {
        if let markdown {
            // A container element: an identifier set on the bare stack would be copied onto
            // every block inside it, hiding the table's own `chat-markdown-table`.
            ChatMarkdownView(markdown: markdown, tone: .context)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("chat-ask-form-context")
        } else if let plain {
            Text(plain).font(Typography.app(size * textScale)).foregroundStyle(Palette.textDim)
                .lineSpacing(0.5)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("chat-ask-form-context")
        }
    }
    /// 6B option row: lettered row (`A`, `B`, …), hairline separators, neutral raised fill
    /// when selected, and a trailing check or multibox indicator. A pick never moves on by
    /// itself; the footer's Continue/Review/Done does.
    private func optionRow(_ option: AskFormOption, index: Int, in field: AskFormField) -> some View {
        let selected = mode == .answer && draft.state(field).options.contains(option.value)
        let readOnly = mode != .answer
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            AppHaptics.selection()
            draft.choose(option.value, in: field)
            focused = false
        } label: {
            HStack(alignment: .center, spacing: DesignTokens.Space.stackLarge) {
                Text(Self.optionLetter(index))
                    .font(Typography.machine(12 * textScale, .medium))
                    .foregroundStyle(selected ? Palette.text : Palette.textFaint)
                    .frame(width: 18, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                    Text(option.label)
                        .font(Typography.app(14 * textScale, .medium))
                        .lineSpacing(0.5)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if option.checked {
                        Text("Recommended")
                            .font(Typography.app(12.5 * textScale))
                            .foregroundStyle(Palette.textDim)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !readOnly {
                    rowIndicator(multi: field.multi, selected: selected, enabled: interactive && !option.disabled)
                }
            }
            .foregroundStyle(readOnly ? Palette.textDim : Palette.text)
            .padding(.horizontal, DesignTokens.Space.stackMedium)
            .padding(.vertical, 10)
            .frame(minHeight: 40)
            .background(shape.fill(selected ? Palette.surfaceRaised : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(AskFormRowStyle())
        .disabled(!interactive || option.disabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("chat-ask-form-option-\(index)")
    }

    @ViewBuilder
    private func rowIndicator(multi: Bool, selected: Bool, enabled: Bool) -> some View {
        if multi {
            AskFormMark(multi: true, checked: selected, enabled: enabled)
        } else {
            AskFormIcon.check.view(size: 15, weight: 2.2)
                .foregroundStyle(Palette.text)
                .opacity(selected ? 1 : 0)
        }
    }

    /// 6B-2 "Something else" row: zero fill and zero outer box when selected — a single 1pt
    /// underline strictly under the option-title column, brightening to ink on focus, with
    /// text starting at the exact same x and typography as option titles.
    @ViewBuilder
    private func otherRow(_ field: AskFormField) -> some View {
        let letter = Self.optionLetter(field.options.count)
        let readOnly = mode != .answer
        if mode == .answer, let other = draft.state(field).other {
            HStack(alignment: .center, spacing: DesignTokens.Space.stackLarge) {
                Text(letter)
                    .font(Typography.machine(12 * textScale, .medium))
                    .foregroundStyle(Palette.text)
                    .frame(width: 18, alignment: .center)
                    .accessibilityHidden(true)

                // Wraps like the mockup's field, so Return arrives as a newline: it only puts
                // the keyboard away; Continue moves on.
                TextField(
                    "",
                    text: Binding(get: { other }, set: { text in
                        guard text.contains("\n") else { return draft.setOther(text, in: field) }
                        draft.setOther(text.replacingOccurrences(of: "\n", with: ""), in: field)
                        focused = false
                    }),
                    prompt: Text("Something else…").foregroundColor(Palette.textFaint),
                    axis: .vertical
                )
                .font(Typography.app(14 * textScale, .medium))
                .foregroundStyle(Palette.text)
                .tint(Palette.text)
                .lineSpacing(0.5)
                .focused($focused)
                .disabled(!interactive)
                .submitLabel(.done)
                .padding(.bottom, 3)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(draft.errors[field.name] != nil ? Palette.died : focused ? Palette.text : Palette.hairline)
                        .frame(height: DesignTokens.Size.hairline)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Something else")
                .accessibilityIdentifier("chat-ask-form-other-field")

                rowIndicator(multi: field.multi, selected: true, enabled: interactive)
            }
            .padding(.horizontal, DesignTokens.Space.stackMedium)
            .padding(.vertical, 10)
            .frame(minHeight: 40)
            .contentShape(Rectangle())
            .onTapGesture { if interactive { focused = true } }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat-ask-form-other-open")
        } else {
            Button {
                AppHaptics.selection()
                draft.chooseOther(in: field)
                // The field appears with this change: focus it once it is there.
                if draft.state(field).other != nil { DispatchQueue.main.async { focused = true } }
            } label: {
                HStack(alignment: .center, spacing: DesignTokens.Space.stackLarge) {
                    Text(letter)
                        .font(Typography.machine(12 * textScale, .medium))
                        .foregroundStyle(Palette.textFaint)
                        .frame(width: 18, alignment: .center)
                        .accessibilityHidden(true)

                    Text("Something else")
                        .font(Typography.app(14 * textScale, .medium))
                        .foregroundStyle(Palette.textDim)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !readOnly {
                        rowIndicator(multi: field.multi, selected: false, enabled: interactive)
                    }
                }
                .padding(.horizontal, DesignTokens.Space.stackMedium)
                .padding(.vertical, 10)
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(AskFormRowStyle())
            .disabled(!interactive)
            .accessibilityIdentifier("chat-ask-form-other")
        }
    }

    @ViewBuilder
    private func textInput(_ field: AskFormField) -> some View {
        let state = draft.state(field)
        if mode == .answer {
            TextField("", text: Binding(get: { state.text }, set: { draft.setText($0, in: field) }),
                      prompt: Text(field.placeholder ?? "").foregroundColor(Palette.textFaint),
                      axis: field.inputType == "textarea" ? .vertical : .horizontal)
                .font(Typography.app(15 * textScale))
                .keyboardType(Self.keyboard(field.inputType))
                .textInputAutocapitalization(["email", "url"].contains(field.inputType ?? "")
                                             ? TextInputAutocapitalization.never : .sentences)
                .focused($focused)
                .disabled(!interactive)
                .padding(.vertical, DesignTokens.Space.stackMedium)
                .herdrField(invalid: draft.errors[field.name] != nil, focused: focused)
                .accessibilityIdentifier("chat-ask-form-text")
        } else {
            // Read-only: omp's prefilled value in full (a textarea's every line), else
            // the placeholder, as the Terminal shows it.
            let value = state.text
            Text(value.isEmpty ? field.placeholder ?? "" : value)
                .font(Typography.app(15 * textScale))
                .foregroundStyle(value.isEmpty ? Palette.textFaint : Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DesignTokens.Space.stackLarge).padding(.vertical, 7)
                .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
                    .strokeBorder(Palette.hairlineQuiet, lineWidth: DesignTokens.Size.hairline))
                .accessibilityIdentifier("chat-ask-form-text")
        }
    }

    private static func keyboard(_ inputType: String?) -> UIKeyboardType {
        switch inputType {
        case "number": return .decimalPad
        case "email": return .emailAddress
        case "url": return .URL
        default: return .default
        }
    }

    // MARK: The review

    private var review: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 0) {
                Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
                ForEach(Array(draft.fields.enumerated()), id: \.offset) { index, field in
                    Button {
                        draft.edit(index)
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(field.title ?? field.name).font(Typography.app(13 * textScale))
                                    .foregroundStyle(Palette.textDim)
                                    .lineSpacing(0.5)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(draft.answerText(field)).font(Typography.app(14 * textScale, .medium))
                                    .foregroundStyle(Palette.text)
                                    .lineSpacing(0.5)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            HStack(spacing: 4) {
                                if draft.isChanged(field) {
                                    Text("Changed").font(Typography.app(12.5 * textScale, .semibold))
                                        .foregroundStyle(Palette.text)
                                        .fixedSize()
                                        .accessibilityIdentifier("chat-ask-form-changed")
                                }
                                AskFormIcon.chevronRight.view(size: 15).foregroundStyle(Palette.textFaint)
                            }
                        }
                        .padding(.vertical, 9)
                        .padding(.horizontal, DesignTokens.Space.stackMedium)
                        .overlay(alignment: .top) {
                            if index > 0 { Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(answering)
                    .accessibilityIdentifier("chat-ask-form-review-\(index)")
                }
                Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
            }
        }
    }

    // MARK: The footer

    /// The mode's controls, then the card's problem in every mode: Dismiss shows in all of
    /// them, and its refusal must too (herdrup#782).
    @ViewBuilder
    private var footer: some View {
        modeFooter
        if let problem {
            VStack(alignment: .leading, spacing: 8) {
                Text(problem.message).font(Typography.app(13 * textScale)).foregroundStyle(Palette.waiting)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-ask-problem")
                if problem.offersTerminal && !modeOffersTerminal { terminalButton }
            }
            .padding(.top, 10)
        }
    }

    /// The mode's footer already has "Answer in Terminal".
    private var modeOffersTerminal: Bool {
        switch mode {
        case .browse(let offersTerminal): return offersTerminal
        case .needsTerminal: return true
        case .waiting, .answer: return false
        }
    }

    @ViewBuilder
    private var modeFooter: some View {
        switch mode {
        case .waiting(let owner):
            // Every field is read on its own step; the owner answers.
            navigation(next: .link("Next"))
            HStack(spacing: 8) {
                StatusDot(.waiting)
                Text("WAITING FOR \(owner.uppercased()) TO ANSWER")
                    .font(Typography.machine(10.5 * textScale, .semibold)).tracking(1.2).foregroundStyle(Palette.waiting)
            }
            .padding(.top, 10)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat-ask-waiting")
        case .browse(let offersTerminal):
            navigation(next: .link("Next"))
            if offersTerminal { terminalButton.padding(.top, 10) }
        case .needsTerminal:
            navigation(next: .link("Next"))
            VStack(alignment: .leading, spacing: 8) {
                Text("This question needs the Terminal").font(Typography.app(13 * textScale))
                    .foregroundStyle(Palette.waiting)
                    .accessibilityIdentifier("chat-ask-needs-terminal")
                terminalButton
            }
            .padding(.top, 10)
        case .answer:
            if draft.isReviewing {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    Button {
                        AppHaptics.notification(.success)
                        onSubmit()
                    } label: {
                        HStack(spacing: DesignTokens.Space.stackSmall) {
                            if answering { Spinner(diameter: (13.5 * textScale * Typography.scale).rounded()) }
                            Text(answering ? "Submitting…" : "Submit")
                        }
                    }
                    .buttonStyle(AskFormInkButtonStyle(textScale: textScale))
                    .disabled(answering || !draft.isComplete)
                    .accessibilityIdentifier("chat-ask-form-submit")

                    backLink
                    dismissLink
                    Spacer(minLength: 0)
                }
                .padding(.top, 10)
            } else if let field = draft.currentField {
                // Nothing moves on by itself: one forward button, Done back to the review when
                // the step was opened from it, Review on the last step, else Continue.
                let title = draft.editingFromReview ? "Done"
                    : draft.step == draft.fields.count - 1 ? "Review" : "Continue"
                navigation(next: .button(title, enabled: draft.isComplete(field)))
            }
        }
    }

    private enum Next {
        case link(String)
        case button(String, enabled: Bool)
    }

    private func navigation(next: Next) -> some View {
        HStack(spacing: DesignTokens.Space.stackSmall) {
            switch next {
            case .link(let title):
                backLink
                dismissLink
                Spacer(minLength: 8)
                let enabled = draft.step < draft.fields.count - 1
                Button { draft.step += 1 } label: { link(title, chevron: .chevronRight) }
                    .buttonStyle(.capsule(.plain, .compact, textScale: textScale))
                    .disabled(!enabled)
                    .accessibilityIdentifier("chat-ask-form-next")
            case .button(let title, let enabled):
                Button {
                    focused = false
                    draft.advance()
                } label: {
                    Text(title)
                }
                .buttonStyle(AskFormInkButtonStyle(textScale: textScale))
                .disabled(!enabled || !interactive)
                .accessibilityIdentifier("chat-ask-form-next")
                backLink
                dismissLink
                Spacer(minLength: 0)
            }
        }
        .padding(.top, 10)
    }

    /// Back is a quiet ghost button shown whenever there is an earlier step.
    @ViewBuilder
    private var backLink: some View {
        if draft.step > 0 {
            Button("Back") {
                focused = false
                draft.back()
            }
            .buttonStyle(.capsule(.plain, .compact, textScale: textScale))
            .disabled(answering)
            .accessibilityIdentifier("chat-ask-form-back")
        }
    }

    /// "Dismiss": Esc on omp's dialog (`agent.dismiss_ask`), so the ask ends cancelled.
    /// A plain capsule next to Back, never a destructive colour.
    @ViewBuilder
    private var dismissLink: some View {
        if let onDismiss {
            Button("Dismiss") {
                focused = false
                onDismiss()
            }
            .buttonStyle(.capsule(.plain, .compact, textScale: textScale))
            .disabled(answering)
            .accessibilityIdentifier("chat.ask.dismiss")
        }
    }

    private func link(_ title: String, chevron: AskFormIcon) -> some View {
        HStack(spacing: 3) {
            Text(title)
            chevron.view(size: 13)
        }
    }

    private var terminalButton: some View {
        Button(action: onOpenTerminal) {
            HStack(spacing: 6) {
                Image(systemName: "terminal").font(.system(size: 12 * textScale, weight: .semibold))
                Text("Answer in Terminal")
            }
        }
        .buttonStyle(.capsule(textScale: textScale))
        .accessibilityIdentifier("chat-ask-terminal")
    }
}

// MARK: - Style

/// An option's leading mark (desktop `.ask-form-mark`): a `Size.check` circle (radio) or
/// rounded square (checkbox) with a faint edge on `surface`; checked, it fills `brand` with an
/// `onAccent` dot or check. Hidden from VoiceOver: the row carries `.isSelected`.
struct AskFormMark: View {
    let multi: Bool
    let checked: Bool
    let enabled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let side = DesignTokens.Size.check
        let shape = multi
            ? AnyShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.badgeSquare, style: .continuous))
            : AnyShape(Circle())
        let edge = !enabled ? Palette.hairline : checked ? Palette.brand : Palette.textFaint
        let fill = !enabled ? Palette.ground : checked ? Palette.brand : Palette.surface
        shape.fill(fill)
            .overlay(shape.stroke(edge, lineWidth: DesignTokens.Size.hairline))
            .overlay {
                if checked {
                    Group {
                        if multi {
                            AskFormIcon.check.view(size: side * 0.7, weight: 3).foregroundStyle(Palette.onAccent)
                        } else {
                            Circle().fill(Palette.onAccent)
                                .frame(width: DesignTokens.Size.statusDot, height: DesignTokens.Size.statusDot)
                        }
                    }
                    .transition(AppMotion.badgeTransition(reduceMotion: reduceMotion))
                }
            }
            .frame(width: side, height: side)
            .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: checked)
            .accessibilityHidden(true)
    }
}

/// An option row: a light press, and no fade when disabled. The plain style fades a
/// disabled label, but a read-only form (a guest, an older server) is drawn in the design's
/// own read-only colours, which the row sets itself.
struct AskFormRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(AskFormRowPressLook(pressed: configuration.isPressed))
    }
}

private struct AskFormRowPressLook: ViewModifier {
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed && !reduceMotion && AppMotion.allowed ? 0.985 : 1)
            .opacity(pressed ? 0.85 : 1)
            .animation(AppMotion.press(reduceMotion: reduceMotion), value: pressed)
    }
}

/// 6B primary ink pill button (Continue / Review / Done / Submit): high-contrast ink fill
/// (`Palette.text`) with ground text (`Palette.ground`), capsule radius, 44pt touch target.
private struct AskFormInkButtonStyle: ButtonStyle {
    var textScale: CGFloat = 1
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let height = (34 * Typography.scale * textScale).rounded()
        configuration.label
            .font(Typography.app(13.5 * textScale, .semibold))
            .foregroundStyle(Palette.ground)
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .frame(minHeight: height)
            .background(Capsule().fill(Palette.text))
            .contentShape(.interaction, TouchTarget(dy: max(0, (44 - height) / 2)))
            .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion && AppMotion.allowed ? 0.97 : 1)
            .animation(AppMotion.press(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

enum AskFormStyle {
    static var card: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous).fill(Palette.surface)
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
    }
}

/// The mockup's stroked icons (24-unit grid, round caps), drawn rather than taken from SF
/// Symbols so their weight matches the design.
enum AskFormIcon {
    case chevronLeft, chevronRight, check

    private var points: [CGPoint] {
        switch self {
        case .chevronLeft: return [CGPoint(x: 15, y: 18), CGPoint(x: 9, y: 12), CGPoint(x: 15, y: 6)]
        case .chevronRight: return [CGPoint(x: 9, y: 18), CGPoint(x: 15, y: 12), CGPoint(x: 9, y: 6)]
        case .check: return [CGPoint(x: 5, y: 12.5), CGPoint(x: 9.5, y: 17), CGPoint(x: 19, y: 7.5)]
        }
    }

    /// `weight` is the stroke in grid units (the mockup's `stroke-width`).
    func view(size: CGFloat, weight: CGFloat = 2) -> some View {
        Path { path in
            path.addLines(points.map { CGPoint(x: $0.x * size / 24, y: $0.y * size / 24) })
        }
        .stroke(style: StrokeStyle(lineWidth: weight * size / 24, lineCap: .round, lineJoin: .round))
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
