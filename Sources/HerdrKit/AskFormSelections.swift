import Foundation

/// What the person picked on an omp form ask so far, field by field, starting from omp's
/// defaults (its recommendation). Pure, so the Chat's stepper and its tests share the rules
/// `agent.answer_form` is sent with.
public struct AskFormSelections: Sendable, Equatable {
    public struct FieldState: Sendable, Equatable {
        /// The chosen option values, in the form's order (a radio holds at most one).
        public var options: [String]
        /// Other's text; nil while Other is not chosen.
        public var other: String?
        /// A text field's value.
        public var text: String

        public init(options: [String] = [], other: String? = nil, text: String = "") {
            self.options = options
            self.other = other
            self.text = text
        }
    }

    public let form: AskForm
    /// Only what the person changed, by the field's place in the form: an untouched field reads
    /// its own default, also where two fields share a name (such a form is read-only, but each
    /// field shows its own value).
    private var edits: [Int: FieldState] = [:]

    public init(form: AskForm) {
        self.form = form
    }

    public static func defaultState(_ field: AskFormField) -> FieldState {
        FieldState(options: field.defaultValues, other: nil, text: field.value ?? "")
    }

    /// The field's place in the form. Two identical fields share the first's, which is no
    /// loss: they have the same default, and a form with duplicate names is not answerable.
    private func index(_ field: AskFormField) -> Int? { form.fields.firstIndex(of: field) }

    public func state(_ field: AskFormField) -> FieldState {
        index(field).flatMap { edits[$0] } ?? Self.defaultState(field)
    }

    private mutating func update(_ field: AskFormField, _ change: (inout FieldState) -> Void) {
        guard let index = index(field) else { return }
        var state = state(field)
        change(&state)
        edits[index] = state
    }

    /// A radio that may be left without an answer: optional, and omp checked none of it.
    private static func mayBeUnanswered(_ field: AskFormField) -> Bool {
        !field.multi && !field.required && field.defaultValues.isEmpty
    }

    /// The value as it would be sent: an Other left empty counts as not chosen.
    private func settled(_ field: AskFormField) -> FieldState {
        var state = state(field)
        if let other = state.other, other.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { state.other = nil }
        return state
    }

    public func isChanged(_ field: AskFormField) -> Bool { settled(field) != Self.defaultState(field) }

    /// Picks `value`: a radio's only choice (Other closes), a checkbox toggled.
    public mutating func choose(_ value: String, in field: AskFormField) {
        update(field) { state in
            if field.multi {
                if state.options.contains(value) {
                    state.options.removeAll { $0 == value }
                } else {
                    let chosen = Set(state.options + [value])
                    state.options = field.options.map(\.value).filter(chosen.contains)
                }
            } else {
                state.options = [value]
                state.other = nil
            }
        }
    }

    /// Opens Other's text (a radio drops its option); on a checkbox group Other toggles.
    public mutating func chooseOther(in field: AskFormField) {
        update(field) { state in
            if field.multi {
                state.other = state.other == nil ? "" : nil
            } else {
                state.options = []
                if state.other == nil { state.other = "" }
            }
        }
    }

    public mutating func setOther(_ text: String, in field: AskFormField) {
        update(field) { $0.other = text }
    }

    public mutating func setText(_ text: String, in field: AskFormField) {
        update(field) { $0.text = text }
    }

    /// An Other left empty closes when its step is left: a checkbox group's, and an optional
    /// radio's without a default, which is unanswered again. Any other radio's stays open:
    /// its step cannot be left until it has text or an option.
    public mutating func dropEmptyOther(in field: AskFormField) {
        guard field.multi || Self.mayBeUnanswered(field), let other = state(field).other,
              other.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        update(field) { $0.other = nil }
    }

    /// Whether the field can be left forward: a radio needs an option or Other's text unless
    /// it may be left unanswered, and a required field a value.
    public func isComplete(_ field: AskFormField) -> Bool {
        let raw = state(field)
        let state = settled(field)
        switch field.kind {
        case .choice:
            if !field.multi {
                if Self.mayBeUnanswered(field) { return true }
                if raw.other != nil { return state.other != nil }
                return !state.options.isEmpty
            }
            return !field.required || !state.options.isEmpty || state.other != nil
        case .text:
            return !field.required || !state.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .unknown:
            return true
        }
    }

    public var isComplete: Bool { form.fields.allSatisfy(isComplete) }

    /// Only the changed fields: herdr keeps omp's default for every field left out, so an
    /// untouched form sends `[:]` ("accept the recommendations").
    public var values: [String: AskFormValue] {
        var values: [String: AskFormValue] = [:]
        for field in form.fields where isChanged(field) {
            let state = settled(field)
            switch field.kind {
            case .choice:
                // herdr refuses a disabled option in `values` and keeps its state itself.
                let disabled = Set(field.options.filter(\.disabled).map(\.value))
                values[field.name] = .choice(options: state.options.filter { !disabled.contains($0) },
                                             other: state.other)
            case .text: values[field.name] = .text(state.text)
            case .unknown: break
            }
        }
        return values
    }

    /// What the field's answer reads as in the review: the option labels and Other's text.
    public func answerText(_ field: AskFormField) -> String {
        let state = settled(field)
        switch field.kind {
        case .choice:
            let all = field.options.filter { state.options.contains($0.value) }.map(\.label) + (state.other.map { [$0] } ?? [])
            return all.isEmpty ? "No answer" : all.joined(separator: ", ")
        case .text:
            return state.text.isEmpty ? "No answer" : state.text
        case .unknown:
            return ""
        }
    }

    /// The answers as omp records them (`details.answers`: labels comma-joined, `Other: <text>`),
    /// for the card until the transcript reports omp's own.
    public var answers: [AskFormAnswer] {
        form.fields.filter { $0.kind != .unknown }.map { field in
            let state = settled(field)
            let answer: String
            switch field.kind {
            case .text:
                answer = state.text
            default:
                answer = (field.options.filter { state.options.contains($0.value) }.map(\.label)
                          + (state.other.map { ["Other: \($0)"] } ?? [])).joined(separator: ", ")
            }
            return AskFormAnswer(name: field.name, question: field.title ?? field.name, answer: answer)
        }
    }
}

/// What a form ask's card shows.
public enum AskFormCardPhase: Sendable, Equatable {
    case ended, answered, sent, open

    /// `canFill`: the form is pending here, with its draft.
    public init(ask: TranscriptAsk, canFill: Bool) {
        if ask.formStatus == .timedOut || ask.formStatus == .cancelled {
            self = .ended
        } else if ask.formAnswer != nil || ask.formStatus == .answered || ask.answer != nil {
            self = .answered
        } else if ask.sentFormAnswer != nil {
            self = .sent
        } else if ask.formStatus != nil {
            self = .ended
        } else {
            self = canFill ? .open : .ended
        }
    }

    /// Whether the card, coming from `previous`, has just learned that the answer was accepted.
    /// Once per answer: omp recording one that already showed as sent is no news.
    public func confirmsAnswer(after previous: AskFormCardPhase) -> Bool {
        switch self {
        case .sent: return true
        case .answered: return previous != .sent
        case .ended, .open: return false
        }
    }
}

/// The card's read-only answered/sent summary: an optional card-level heading and one
/// structured row per non-empty answer, so multi-question forms show every question above its
/// answer while single-question forms without an intro don't repeat the header inside row 1.
public struct AskFormSummary: Sendable, Equatable {
    public struct Row: Sendable, Equatable {
        public let number: Int
        public let question: String?
        public let answer: String

        public init(number: Int, question: String?, answer: String) {
            self.number = number
            self.question = question
            self.answer = answer
        }
    }

    public let heading: String?
    public let rows: [Row]

    public init(heading: String?, rows: [Row]) {
        self.heading = heading
        self.rows = rows
    }
}

extension AskForm {
    /// One answer as the card's answered and sent summaries show it. omp records a choice
    /// field's Other as "Other: <text>", which shows as the text, as the review showed it.
    /// Anything else shows as recorded: a text field's answer, an option labelled "Other: …",
    /// or an answer whose field this form does not have.
    public func summaryLine(_ answer: AskFormAnswer) -> String {
        let prefix = "Other: "
        guard answer.answer.hasPrefix(prefix),
              let field = fields.first(where: { $0.name == answer.name }),
              field.kind == .choice, field.other,
              !field.options.contains(where: { $0.label == answer.answer }) else { return answer.answer }
        return String(answer.answer.dropFirst(prefix.count))
    }

    /// Maps `form_answer` (or older transcripts' fallback `answer` lines) into the card's
    /// heading and per-answer rows.
    ///
    /// - `heading` is `intro` when non-empty, else the first field's `title` only when there is
    ///   a single answered row that doesn't belong to a different field, so a single-question form
    ///   uses the question as its header without repeating it inside row 1, while a
    ///   multi-question form without `intro` shows each question above its own answer. A form
    ///   with no answers at all keeps that title too, or nothing would say what was asked.
    /// - Empty/whitespace-only answers (including stripped `Other:`) are omitted.
    public func answeredSummary(answers: [AskFormAnswer]?, fallbackLines: [String]? = nil) -> AskFormSummary {
        let rawRows: [(question: String?, answer: String)]
        if let answers {
            rawRows = answers.compactMap { answer in
                let text = summaryLine(answer).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return (resolvedQuestion(for: answer), text)
            }
        } else {
            rawRows = (fallbackLines ?? []).compactMap { line in
                let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return (nil, text)
            }
        }

        let nonEmptyIntro = Self.trimmedNonEmpty(intro)
        let firstFieldTitle = Self.trimmedNonEmpty(fields.first?.title)
        let heading: String?
        if let nonEmptyIntro {
            heading = nonEmptyIntro
        } else if rawRows.isEmpty
                    || (rawRows.count == 1 && (fields.count <= 1 || rawRows[0].question == firstFieldTitle)) {
            heading = firstFieldTitle
        } else {
            heading = nil
        }

        let rows = rawRows.enumerated().map { index, raw in
            let question = (rawRows.count > 1 || raw.question != heading) ? raw.question : nil
            return AskFormSummary.Row(number: index + 1, question: question, answer: raw.answer)
        }
        return AskFormSummary(heading: heading, rows: rows)
    }

    private func resolvedQuestion(for answer: AskFormAnswer) -> String? {
        if let question = Self.trimmedNonEmpty(answer.question) { return question }
        let title = fields.first(where: { $0.name == answer.name })?.title
        return Self.trimmedNonEmpty(title)
    }

    private static func trimmedNonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
