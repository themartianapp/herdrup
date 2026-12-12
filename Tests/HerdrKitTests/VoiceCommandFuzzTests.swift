import Foundation
import XCTest
@testable import HerdrKit

/// Seeded property test: 300 generated utterances, identical on every run.
final class VoiceCommandFuzzTests: XCTestCase {
    /// Numerical Recipes LCG: deterministic across platforms, unlike `SystemRandomNumberGenerator`.
    private struct LCG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
    }

    private static let vocabulary = [
        "open", "tell", "ask", "go", "to", "switch", "show", "cancel", "clear", "press", "enter", "send",
        "the", "a", "please", "okay", "hey", "that", "run", "tests", "fix", "bug", "me", "about", "file",
        "jarvis", "Herder", "app", "Anio", "fleet", "up", "l", "m", "opt", "agent", "two", "3", "Phobos",
        "Agy", "Shrincs", "noted", ",", ".", "!", "-", "—", "é", "日本", "🙂", "", "  ", "x", "zz",
    ]

    func testGeneratedUtterancesNeverActOnABelowThresholdAgent() {
        var rng = LCG(state: 0xD11C_0DE5_EED)
        let agents = AgentNameMatcherTests.names.map { VoiceAgent(id: "pane-\($0)", name: $0) }
        let matcher = AgentNameMatcher(agents: agents)

        for _ in 0..<300 {
            let count = Int.random(in: 0...9, using: &rng)
            var words = (0..<count).map { _ in Self.vocabulary.randomElement(using: &rng) ?? "" }
            // Mutate a letter now and then, like a recogniser misspelling a name.
            if !words.isEmpty, Bool.random(using: &rng) {
                let i = Int.random(in: 0..<words.count, using: &rng)
                var chars = Array(words[i])
                if !chars.isEmpty {
                    chars[Int.random(in: 0..<chars.count, using: &rng)] = "aeiouy".randomElement(using: &rng) ?? "a"
                }
                words[i] = String(chars)
            }
            let transcript = words.joined(separator: " ")
            let resolution = VoiceCommandResolver.resolve(transcript, matcher: matcher)

            switch resolution {
            case .open(let match), .tell(let match, _, _):
                // Independently re-score: the acted-on agent must clear the threshold.
                let rescored = matcher.score(match.query, agent: match.agent)?.score ?? 0
                XCTAssertGreaterThanOrEqual(rescored, AgentNameMatcher.acceptThreshold, transcript)
                XCTAssertEqual(rescored, match.score, accuracy: 1e-9, transcript)
                if case .tell(_, let message, _) = resolution {
                    XCTAssertFalse(message.isEmpty, transcript)
                }
            case .ambiguous(let choices):
                XCTAssertGreaterThan(Set(choices.map(\.match.agent.id)).count, 1, transcript)
                for choice in choices {
                    XCTAssertGreaterThanOrEqual(choice.match.score, AgentNameMatcher.acceptThreshold, transcript)
                }
            case .submit(let text):
                XCTAssertFalse(text.lowercased().hasSuffix("press enter"), transcript)
            case .dictation, .cancel, .noAgent:
                break
            }

            // Plain cancel, however decorated with case and punctuation, always cancels.
            let decorated = (Bool.random(using: &rng) ? "Cancel" : "cancel") + ([".", "!", "", ","].randomElement(using: &rng) ?? "")
            XCTAssertEqual(VoiceCommandResolver.resolve(decorated, matcher: matcher), .cancel, decorated)
        }
    }
}
