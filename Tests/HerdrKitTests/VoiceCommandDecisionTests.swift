import Foundation
import XCTest
@testable import HerdrKit

final class VoiceCommandDecisionTests: XCTestCase {
    private let studio = VoiceCommandScope(host: "studio:7777", session: nil)
    private let matcher = AgentNameMatcher(agents: AgentNameMatcherTests.names.map {
        VoiceAgent(id: "pane-\($0)", name: $0)
    })
    private var jarvis: VoiceAgent { VoiceAgent(id: "pane-jarvis", name: "jarvis") }

    private func decide(
        _ transcript: String,
        final: Bool = true,
        startedIn: VoiceCommandScope? = nil,
        now: VoiceCommandScope? = nil,
        surface: VoiceCommandSurface = .composer,
        policy: VoiceCommandPolicy = .owner,
        matcher: AgentNameMatcher? = nil
    ) -> VoiceCommandAction {
        let start = startedIn ?? studio
        return VoiceCommandDecider.decide(
            capture: VoiceCapture(scope: start), transcript: transcript, transcriptIsFinal: final,
            matcher: matcher ?? self.matcher, currentScope: now ?? start, surface: surface, policy: policy)
    }

    /// A command that names no agent never falls back to the composer it was dictated in.
    func testNoAgentNeverSubmitsToTheActiveComposer() {
        XCTAssertEqual(decide("tell me a joke press enter"), .notice(.noAgent("me")))
        XCTAssertEqual(decide("open the file press enter"), .notice(.noAgent("the file")))
        XCTAssertEqual(decide("tell me a joke press enter", surface: .commandCapture), .notice(.noAgent("me")))
    }

    /// Only a settled transcript sends: an unfinished "press enter" leaves the text unsent, an
    /// unfinished tell only drafts, and an unfinished ambiguous tell offers choices that draft.
    func testOnlyAFinalTranscriptSends() {
        XCTAssertEqual(decide("fix the build press enter"), .submitToActive("fix the build"))
        XCTAssertEqual(decide("fix the build press enter", final: false), .unsent("fix the build"))
        XCTAssertEqual(decide("tell jarvis run the tests press enter"),
                       .tell(jarvis, message: "run the tests", send: true))
        XCTAssertEqual(decide("tell jarvis run the tests press enter", final: false),
                       .tell(jarvis, message: "run the tests", send: false))
        XCTAssertEqual(decide("open jarvis", final: false), .open(jarvis))

        let twins = AgentNameMatcher(agents: [VoiceAgent(id: "a", name: "agent-2"), VoiceAgent(id: "b", name: "agent-3")])
        guard case .picker(let picker) = decide("tell agent fix it press enter", final: false, matcher: twins) else {
            return XCTFail("an ambiguous name must ask")
        }
        XCTAssertEqual(Set(picker.choices.map(\.intent)), [.tell(message: "fix it", submit: false)])
        guard let first = picker.choices.first else { return XCTFail() }
        XCTAssertEqual(VoiceCommandDecider.choose(first, from: picker, matcher: twins, currentScope: studio),
                       .tell(first.match.agent, message: "fix it", send: false))
    }

    /// A capture acts only in the session it started in, and so does its picker.
    func testAScopeChangeActsOnNothing() {
        let other = VoiceCommandScope(host: "studio:7777", session: "work")
        XCTAssertEqual(decide("tell jarvis run the tests press enter", now: other), .notice(.scopeChanged))
        XCTAssertEqual(decide("open jarvis", now: VoiceCommandScope(host: "laptop:7777", session: nil)),
                       .notice(.scopeChanged))
        XCTAssertEqual(VoiceCommandDecider.decide(
            capture: VoiceCapture(scope: studio), transcript: "fix it press enter", transcriptIsFinal: true,
            matcher: matcher, currentScope: nil, surface: .composer, policy: .owner), .notice(.scopeChanged))

        let twins = AgentNameMatcher(agents: [VoiceAgent(id: "a", name: "agent-2"), VoiceAgent(id: "b", name: "agent-3")])
        guard case .picker(let picker) = decide("open agent", matcher: twins), let choice = picker.choices.first else {
            return XCTFail("an ambiguous name must ask")
        }
        XCTAssertEqual(VoiceCommandDecider.choose(choice, from: picker, matcher: twins, currentScope: other),
                       .notice(.scopeChanged))
    }

    /// A picked agent that left the roster while the picker was up is not opened.
    func testAPickedAgentThatLeftIsNotOpened() {
        let twins = AgentNameMatcher(agents: [VoiceAgent(id: "a", name: "agent-2"), VoiceAgent(id: "b", name: "agent-3")])
        guard case .picker(let picker) = decide("open agent", matcher: twins),
              let gone = picker.choices.first(where: { $0.match.agent.id == "a" }) else {
            return XCTFail("an ambiguous name must ask")
        }
        let after = AgentNameMatcher(agents: [VoiceAgent(id: "b", name: "agent-3")])
        XCTAssertEqual(VoiceCommandDecider.choose(gone, from: picker, matcher: after, currentScope: studio),
                       .notice(.agentGone("agent-2")))
    }

    /// Plain speech: the composer keeps it; a command capture drops it.
    func testPlainSpeechBySurface() {
        XCTAssertEqual(decide("refactor the parser"), .draft("refactor the parser"))
        XCTAssertEqual(decide("good morning", surface: .commandCapture), .notice(.notACommand))
        XCTAssertEqual(VoiceCommandNotice.notACommand.text, "Didn't catch a command")
        XCTAssertEqual(decide("refactor the parser", surface: .commandCapture), .notice(.notACommand))
        XCTAssertEqual(decide("refactor the parser press enter", surface: .commandCapture), .notice(.notACommand))
        XCTAssertEqual(decide("cancel", surface: .commandCapture), .notice(.cancelled))
    }

    /// A guest composer's speech is its own text: it never opens or messages the owner's agents,
    /// whatever the scope, and still needs a settled transcript to send.
    func testGuestSpeechNeverReachesTheOwnersAgents() {
        let elsewhere = VoiceCommandScope(host: "laptop:7777", session: nil)
        XCTAssertEqual(decide("open jarvis", policy: .guest), .draft("open jarvis"))
        XCTAssertEqual(decide("tell jarvis run the tests press enter", now: elsewhere, policy: .guest),
                       .submitToActive("tell jarvis run the tests"))
        XCTAssertEqual(decide("tell jarvis run the tests press enter", final: false, policy: .guest),
                       .unsent("tell jarvis run the tests"))
        XCTAssertEqual(decide("never mind", policy: .guest), .notice(.cancelled))
    }
}
