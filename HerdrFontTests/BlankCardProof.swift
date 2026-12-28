import HerdrKit
import SwiftUI
import XCTest
@testable import Herdr

@MainActor
final class BlankCardProof: XCTestCase {
    func testAnsweredBlankForm() throws {
        let form = AskForm(fields: [AskFormField(name: "notes", kind: .text, title: "Anything else?")])
        let ask = TranscriptAsk(questions: [], form: form, formAnswer: [], formStatus: .answered)
        let card = ChatAskFormCard(ask: ask, form: form, pending: nil, viewer: .owner, formsSupported: true,
                                   draft: nil, answering: false, problem: nil, answersRefused: false,
                                   canAnswerHere: true, onSubmit: {}, onOpenTerminal: {}, onDismiss: nil,
                                   onReviewOpened: { _ in }, onReviewLaidOut: { _ in })
        let renderer = ImageRenderer(content: card.frame(width: 350).padding(16).background(Color.black)
            .environment(\.colorScheme, .dark))
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.uiImage)
        let shot = XCTAttachment(image: image)
        shot.name = "blank-optional-question"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertEqual(form.answeredSummary(answers: ask.formAnswer, fallbackLines: ask.answer).heading, "Anything else?")
    }
}
