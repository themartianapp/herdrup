import Foundation
import XCTest
@testable import HerdrKit

final class AgentNameMatcherTests: XCTestCase {
    static let names = [
        "enyo", "jarvis", "fleetup", "herdr", "herdr-app", "shrincs", "noted", "phobos", "agy",
        "llm-opt", "agent-2", "agent-3",
    ]

    private func matcher(aliases: [String: [String]] = [:]) -> AgentNameMatcher {
        AgentNameMatcher(agents: Self.names.map { name in
            VoiceAgent(id: "pane-\(name)", name: name, aliases: aliases[name] ?? [])
        })
    }

    private func assertMatches(
        _ spoken: String, _ expected: String, _ matcher: AgentNameMatcher? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let result = (matcher ?? self.matcher()).match(spoken)
        guard case .match(let match) = result else {
            return XCTFail("\(spoken) -> \(result), expected \(expected)", file: file, line: line)
        }
        XCTAssertEqual(match.agent.name, expected, "\(spoken)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(match.score, AgentNameMatcher.acceptThreshold, file: file, line: line)
    }

    private func assertNoMatch(_ spoken: String, file: StaticString = #filePath, line: UInt = #line) {
        let result = matcher().match(spoken)
        guard case .none = result else {
            return XCTFail("\(spoken) -> \(result), expected none", file: file, line: line)
        }
    }

    func testExactNamesIgnoringCaseAndSeparators() {
        assertMatches("Jarvis", "jarvis")
        assertMatches("HERDR", "herdr")
        assertMatches("herdr app", "herdr-app")
        assertMatches("herdr_app", "herdr-app")
        assertMatches("herdr.app", "herdr-app")
        assertMatches("LLM opt", "llm-opt")
    }

    func testSpeechToTextMisspellings() {
        assertMatches("Anio", "enyo")
        assertMatches("Enio", "enyo")
        assertMatches("Fleet up", "fleetup")
        assertMatches("Herder", "herdr")
        assertMatches("Herder app", "herdr-app")
        assertMatches("Shrinks", "shrincs")
        assertMatches("Noted", "noted")
        assertMatches("Fobos", "phobos")
        assertMatches("Phoebus", "phobos")
        assertMatches("a g y", "agy")
    }

    func testFillerWordsSpelledLettersAndNumbers() {
        assertMatches("the jarvis", "jarvis")
        assertMatches("jarvis agent", "jarvis")
        assertMatches("l l m opt", "llm-opt")
        assertMatches("agent two", "agent-2")
        assertMatches("agent 3", "agent-3")
        assertMatches("agent three", "agent-3")
    }

    func testUserAliasWins() {
        let withAlias = matcher(aliases: ["fleetup": ["the fleet"], "agy": ["antigravity"]])
        assertMatches("antigravity", "agy", withAlias)
        assertMatches("fleet", "fleetup", withAlias)
        XCTAssertEqual(withAlias.score("antigravity", agent: withAlias.agents[8])?.matchedForm, "antigravity")
    }

    func testFederatedBareNameIsASpokenForm() {
        let matcher = AgentNameMatcher(agents: [VoiceAgent(id: "p1", name: "studio/jarvis")])
        guard case .match(let match) = matcher.match("jarvis") else { return XCTFail() }
        XCTAssertEqual(match.agent.id, "p1")
    }

    func testCloseCandidatesAreAmbiguous() {
        let matcher = AgentNameMatcher(agents: [
            VoiceAgent(id: "a", name: "agent-2"), VoiceAgent(id: "b", name: "agent-3"),
        ])
        guard case .ambiguous(let candidates) = matcher.match("agent") else {
            return XCTFail("expected ambiguity, got \(matcher.match("agent"))")
        }
        XCTAssertEqual(Set(candidates.map(\.agent.id)), ["a", "b"])

        let twins = AgentNameMatcher(agents: [
            VoiceAgent(id: "local", name: "jarvis"), VoiceAgent(id: "remote", name: "studio/jarvis"),
        ])
        guard case .ambiguous = twins.match("jarvis") else { return XCTFail("twins must not guess") }

        // A near tie, not an exact one: "herdr iop" is a little closer to one of them, still too
        // close to pick.
        let siblings = AgentNameMatcher(agents: [
            VoiceAgent(id: "app", name: "herdr-app"), VoiceAgent(id: "ios", name: "herdr-ios"),
        ])
        guard case .ambiguous(let near) = siblings.match("herdr iop") else {
            return XCTFail("a near tie must not guess, got \(siblings.match("herdr iop"))")
        }
        XCTAssertEqual(Set(near.map(\.agent.id)), ["app", "ios"])
        XCTAssertNotEqual(near[0].score, near[1].score, "the case must be a near tie, not an exact one")
    }

    func testShortNamesNeedAnExactMatch() {
        let matcher = AgentNameMatcher(agents: [VoiceAgent(id: "x", name: "ox"), VoiceAgent(id: "y", name: "agy")])
        XCTAssertEqual(matcher.score("ax", agent: matcher.agents[0])?.score, 0)
        guard case .match(let match) = matcher.match("ox") else { return XCTFail() }
        XCTAssertEqual(match.agent.id, "x")
    }

    /// A three-letter name never matches by sound: "ago" and "Aggie" are not agy, so "tell ago
    /// …" cannot reach it. An alias is how a user says such a name another way.
    func testThreeLetterNamesNeverMatchBySound() {
        for spoken in ["ago", "Aggie", "agee"] {
            assertNoMatch(spoken)
        }
        assertMatches("Aggie", "agy", matcher(aliases: ["agy": ["aggie"]]))
    }

    func testUnrelatedWordsStayBelowThreshold() {
        assertNoMatch("me about the bug")
        assertNoMatch("the file")
        assertNoMatch("banana")
        assertNoMatch("settings")
        assertNoMatch("")
        assertNoMatch("the")
    }

    func testScoreIsSymmetricInCaseAndBounded() {
        let agent = VoiceAgent(id: "p", name: "fleetup")
        let matcher = AgentNameMatcher(agents: [agent])
        for spoken in ["FLEETUP", "fleet up", "Fleet-Up", "zzz", ""] {
            let score = matcher.score(spoken, agent: agent)?.score ?? 0
            XCTAssertTrue((0...1).contains(score), "\(spoken): \(score)")
        }
        XCTAssertEqual(matcher.score("FLEETUP", agent: agent)?.score, 1)
    }

    func testEditDistance() {
        XCTAssertEqual(AgentNameMatcher.editDistance("kitten", "sitting"), 3)
        XCTAssertEqual(AgentNameMatcher.editDistance("", "abc"), 3)
        XCTAssertEqual(AgentNameMatcher.editDistance("herdr", "herdr"), 0)
    }
}
