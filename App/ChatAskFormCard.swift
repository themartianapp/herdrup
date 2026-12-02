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
        .sensoryFeedback(.success, trigger: cardPhase) { _, new in new == .answered || new == .sent }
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
                Text("Sent · waiting for omp to record it").font(Typography.app(14.5 * textScale))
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
    @State private var selectionTaps = 0
    @State private var submitTaps = 0

    private var interactive: Bool { mode == .answer && !answering }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.bottom, 10)
            if draft.isReviewing, mode == .answer {
                review
            } else if let field = draft.currentField ?? draft.fields.last {
                fieldStep(field)
            }
            footer
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(AskFormStyle.card)
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: draft.step)
        .sensoryFeedback(.selection, trigger: selectionTaps)
        .sensoryFeedback(.selection, trigger: draft.step)
        .sensoryFeedback(.success, trigger: submitTaps)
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

    private var header: some View {
        HStack {
            Text(draft.isReviewing && mode == .answer ? "REVIEW" : "\(min(draft.step, draft.fields.count - 1) + 1) OF \(draft.fields.count)")
                .font(Typography.machine(11 * textScale, .semibold)).tracking(1.2)
                .foregroundStyle(Palette.textFaint)
                .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                .accessibilityIdentifier("chat-ask-form-step")
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                ForEach(draft.fields.indices, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(index < draft.step ? Palette.textDim : index == draft.step ? Palette.text : Palette.hairline)
                        .frame(width: 16, height: 4)
                }
            }
            .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: draft.step)
            .accessibilityHidden(true)
        }
    }

    // MARK: A field

    @ViewBuilder
    private func fieldStep(_ field: AskFormField) -> some View {
        if draft.step == 0, draft.form.intro != nil || draft.form.introMarkdown != nil {
            context(markdown: draft.form.introMarkdown, plain: draft.form.intro, size: 14)
                .padding(.bottom, 10)
        }
        Text(field.title ?? field.name).font(Typography.app(15 * textScale, .semibold)).foregroundStyle(Palette.text)
            .lineSpacing(0.5)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("chat-ask-form-title")
        if field.description != nil || field.descriptionMarkdown != nil {
            context(markdown: field.descriptionMarkdown, plain: field.description, size: 13.5)
                .padding(.top, 4)
        }
        VStack(spacing: 8) {
            switch field.kind {
            case .choice:
                ForEach(Array(field.options.enumerated()), id: \.offset) { index, option in
                    optionRow(option, index: index, in: field)
                }
                if field.other && !field.select { otherRow(field) }
            case .text:
                textInput(field)
            case .unknown:
                EmptyView()
            }
        }
        .padding(.top, 10)
        if let error = draft.errors[field.name] {
            FieldErrorLine(error, textScale: textScale)
                .padding(.top, 8)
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
    /// An option: a radio (single choice) or a checkbox (a list). Neutral selection: the row
    /// takes the `highlight` fill and a hairline edge, its words keep their colour, and the
    /// leading mark (`Size.check`) fills `brand` with a dot or a check. A pick never moves
    /// on by itself; the footer's Next/Review/Done does.
    private func optionRow(_ option: AskFormOption, index: Int, in field: AskFormField) -> some View {
        let selected = mode == .answer && draft.state(field).options.contains(option.value)
        let readOnly = mode != .answer
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.selection, style: .continuous)
        return Button {
            selectionTaps += 1
            draft.choose(option.value, in: field)
            focused = false
        } label: {
            HStack(alignment: .top, spacing: DesignTokens.Space.stackLarge) {
                if !readOnly {
                    AskFormMark(multi: field.multi, checked: selected, enabled: interactive && !option.disabled)
                        .padding(.top, 1)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label).font(Typography.app(15 * textScale, .medium))
                        .lineSpacing(0.5)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if option.checked {
                        Text("Recommended").font(Typography.app(12.5 * textScale, .medium))
                            .foregroundStyle(Palette.textFaint)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(readOnly ? Palette.textDim : Palette.text)
            .padding(.horizontal, DesignTokens.Space.stackLarge).padding(.vertical, 10)
            .frame(minHeight: 40)
            .background(shape.fill(selected ? Palette.highlight : readOnly ? Color.clear : Palette.surfaceRaised))
            .overlay(shape.strokeBorder(readOnly ? Palette.hairlineQuiet : selected ? Palette.hairline : Color.clear,
                                        lineWidth: DesignTokens.Size.hairline))
            .contentShape(shape)
        }
        .buttonStyle(AskFormRowStyle())
        .disabled(!interactive || option.disabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("chat-ask-form-option-\(index)")
    }

    @ViewBuilder
    private func otherRow(_ field: AskFormField) -> some View {
        if mode == .answer, let other = draft.state(field).other {
            VStack(alignment: .leading, spacing: 7) {
                Text("Other").font(Typography.app(12.5 * textScale, .medium)).foregroundStyle(Palette.textDim)
                // Wraps like the mockup's field, so Return arrives as a newline: it only puts
                // the keyboard away; Next moves on.
                TextField("", text: Binding(get: { other }, set: { text in
                    guard text.contains("\n") else { return draft.setOther(text, in: field) }
                    draft.setOther(text.replacingOccurrences(of: "\n", with: ""), in: field)
                    focused = false
                }), axis: .vertical)
                    .font(Typography.app(15 * textScale))
                    .focused($focused)
                    .disabled(!interactive)
                    .submitLabel(.done)
                    .padding(.vertical, DesignTokens.Space.stackMedium)
                    .herdrField(invalid: draft.errors[field.name] != nil, focused: focused)
                    .accessibilityIdentifier("chat-ask-form-other-field")
            }
            .padding(.horizontal, 12).padding(.top, 9).padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceRaised))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat-ask-form-other-open")
        } else {
            Button {
                selectionTaps += 1
                draft.chooseOther(in: field)
                // The field appears with this change: focus it once it is there.
                if draft.state(field).other != nil { DispatchQueue.main.async { focused = true } }
            } label: {
                Text("Other…").font(Typography.app(15 * textScale, .medium))
                    .foregroundStyle(Palette.textDim)
                    .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .overlay(RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(mode == .answer ? Palette.hairline : Palette.hairlineQuiet, lineWidth: 1))
                    .contentShape(RoundedRectangle(cornerRadius: 12))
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
            Text("Check your answers").font(Typography.app(15 * textScale, .semibold)).foregroundStyle(Palette.text)
            VStack(spacing: 0) {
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
                                Text(draft.answerText(field)).font(Typography.app(14.5 * textScale, .medium))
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
                        .overlay(alignment: .top) {
                            if index > 0 { Rectangle().fill(Palette.hairlineQuiet).frame(height: 1) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(answering)
                    .accessibilityIdentifier("chat-ask-form-review-\(index)")
                }
            }
            .padding(.top, 8).padding(.bottom, 12)
            Button {
                submitTaps += 1
                onSubmit()
            } label: {
                Text(answering ? "Submitting…" : "Submit")
            }
            .buttonStyle(.capsule(.filled, .large, fullWidth: true, textScale: textScale, busy: answering))
            .disabled(answering || !draft.isComplete)
            .accessibilityIdentifier("chat-ask-form-submit")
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
                HStack {
                    backLink
                    dismissLink
                    Spacer(minLength: 8)
                    Text("Tap an answer to change it").font(Typography.app(13 * textScale)).foregroundStyle(Palette.textFaint)
                }
                .padding(.top, 12)
                .frame(minHeight: 34 + 12)
            } else if let field = draft.currentField {
                // Nothing moves on by itself: one forward button, Done back to the review when
                // the step was opened from it, Review on the last step, else Next.
                let title = draft.editingFromReview ? "Done"
                    : draft.step == draft.fields.count - 1 ? "Review" : "Next"
                navigation(next: .button(title, enabled: draft.isComplete(field)))
            }
        }
    }

    private enum Next {
        case link(String)
        case button(String, enabled: Bool)
    }

    private func navigation(next: Next) -> some View {
        HStack {
            backLink
            dismissLink
            Spacer(minLength: 8)
            switch next {
            case .link(let title):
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
                .buttonStyle(.capsule(.filled, textScale: textScale))
                .disabled(!enabled || !interactive)
                .accessibilityIdentifier("chat-ask-form-next")
            }
        }
        .padding(.top, 12)
        .frame(minHeight: 34 + 12)
    }

    /// Back, Dismiss and the step links are text actions: plain compact capsules (all capsules,
    /// owner 2026-11-24), dimmed by the capsule style while they can't act.
    private var backLink: some View {
        let enabled = draft.step > 0 && !answering
        return Button {
            focused = false
            draft.back()
        } label: {
            HStack(spacing: 3) {
                AskFormIcon.chevronLeft.view(size: 13)
                Text("Back")
            }
        }
        .buttonStyle(.capsule(.plain, .compact, textScale: textScale))
        .disabled(!enabled)
        .accessibilityIdentifier("chat-ask-form-back")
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
