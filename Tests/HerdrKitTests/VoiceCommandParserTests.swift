import Foundation
import XCTest
@testable import HerdrKit

final class VoiceCommandParserTests: XCTestCase {
    func testParserTable() {
        let table: [(String, VoiceCommand)] = [
            // Trailing "press enter" sends the dictation; nothing else does.
            ("fix the failing test press enter", .submit("fix the failing test")),
            ("Fix the failing test. Press enter.", .submit("Fix the failing test.")),
            ("ship it, PRESS ENTER!", .submit("ship it")),
            ("press enter", .submit("")),
            ("Press Enter.", .submit("")),
            ("fix the failing test and send", .dictation("fix the failing test and send")),
            ("fix the failing test hit enter", .dictation("fix the failing test hit enter")),
            ("press enter to continue", .dictation("press enter to continue")),
            ("then press enter twice", .dictation("then press enter twice")),
            // Cancel is standalone only.
            ("cancel", .cancel),
            ("Cancel.", .cancel),
            ("clear", .cancel),
            ("Clear that", .cancel),
            ("never mind", .cancel),
            ("okay cancel", .cancel),
            ("cancel press enter", .cancel),
            ("cancel the build", .dictation("cancel the build")),
            ("clear the cache and rerun", .dictation("clear the cache and rerun")),
            // Open.
            ("open jarvis", .open(agentQuery: "jarvis")),
            ("Open Herder app.", .open(agentQuery: "Herder app.")),
            ("okay, open the jarvis", .open(agentQuery: "the jarvis")),
            ("go to fleet up", .open(agentQuery: "fleet up")),
            ("switch to agent two", .open(agentQuery: "agent two")),
            ("show enyo", .open(agentQuery: "enyo")),
            ("open", .dictation("open")),
            ("open the file in the left pane now", .dictation("open the file in the left pane now")),
            ("go fleet up", .dictation("go fleet up")),
            // Tell (first interpretation).
            ("tell jarvis to run the tests", .tell(agentQuery: "jarvis", message: "run the tests", submit: false)),
            ("tell jarvis run the tests press enter", .tell(agentQuery: "jarvis", message: "run the tests", submit: true)),
            ("Tell Jarvis, run the tests.", .tell(agentQuery: "Jarvis", message: "run the tests.", submit: false)),
            ("ask enyo that the build is green", .tell(agentQuery: "enyo", message: "the build is green", submit: false)),
            ("tell", .dictation("tell")),
            ("tell jarvis", .dictation("tell jarvis")),
            ("tell jarvis press enter", .submit("tell jarvis")),
        ]
        for (input, expected) in table {
            XCTAssertEqual(VoiceCommandParser.parse(input), expected, "\(input)")
        }
    }

    func testTellOffersEverySplitWithMarkerSplitsFirst() {
        let splits = VoiceCommandParser.interpretations("tell herder app to rebase now")
        XCTAssertEqual(splits.first, .tell(agentQuery: "herder app", message: "rebase now", submit: false))
        XCTAssertTrue(splits.contains(.tell(agentQuery: "herder", message: "app to rebase now", submit: false)))
        XCTAssertFalse(splits.contains(.tell(agentQuery: "herder app", message: "to rebase now", submit: false)))
        for case .tell(let query, let message, _) in splits {
            XCTAssertFalse(query.isEmpty)
            XCTAssertFalse(message.isEmpty)
        }
    }
}

final class VoiceCommandResolverTests: XCTestCase {
    private let matcher = AgentNameMatcher(agents: AgentNameMatcherTests.names.map {
        VoiceAgent(id: "pane-\($0)", name: $0)
    })

    private func resolve(_ transcript: String) -> VoiceCommandResolution {
        VoiceCommandResolver.resolve(transcript, matcher: matcher)
    }

    func testOpenResolvesFuzzyNames() {
        guard case .open(let match) = resolve("open herder app") else { return XCTFail("\(resolve("open herder app"))") }
        XCTAssertEqual(match.agent.id, "pane-herdr-app")
        guard case .open(let llm) = resolve("open l l m opt") else { return XCTFail() }
        XCTAssertEqual(llm.agent.id, "pane-llm-opt")
        guard case .open(let enyo) = resolve("Open Anio.") else { return XCTFail() }
        XCTAssertEqual(enyo.agent.id, "pane-enyo")
    }

    func testTellPicksTheSplitThatNamesAnAgent() {
        guard case .tell(let match, let message, let submit) = resolve("tell fleet up rerun CI press enter") else {
            return XCTFail("\(resolve("tell fleet up rerun CI press enter"))")
        }
        XCTAssertEqual(match.agent.id, "pane-fleetup")
        XCTAssertEqual(message, "rerun CI")
        XCTAssertTrue(submit)

        guard case .tell(let agent2, let hello, false) = resolve("tell agent two hello there") else {
            return XCTFail("\(resolve("tell agent two hello there"))")
        }
        XCTAssertEqual(agent2.agent.id, "pane-agent-2")
        XCTAssertEqual(hello, "hello there")
    }

    /// A word the matcher ignores after a name ("terminal", "chat", "now") belongs to the
    /// message: "Jarvis terminal" names jarvis no better than "Jarvis" does.
    func testTellKeepsIgnoredNameWordsInTheMessage() {
        let cases = [
            ("tell Jarvis terminal crashed again press enter", "terminal crashed again", true),
            ("tell Jarvis chat is down press enter", "chat is down", true),
            ("ask jarvis now what failed", "now what failed", false),
        ]
        for (transcript, expected, submit) in cases {
            guard case .tell(let match, let message, let sends) = resolve(transcript) else {
                XCTFail("\(transcript) -> \(resolve(transcript))"); continue
            }
            XCTAssertEqual(match.agent.id, "pane-jarvis", transcript)
            XCTAssertEqual(message, expected, transcript)
            XCTAssertEqual(sends, submit, transcript)
        }
    }

    /// The speaker's "to"/"that" draws the boundary: words before it belong to the name even when
    /// a shorter prefix already names the agent.
    func testTellMarkerSplitBeatsAShorterName() {
        let cases = [
            ("tell the jarvis agent to deploy press enter", "deploy", true),
            ("tell jarvis's agent to check press enter", "check", true),
            ("ask the jarvis agent that the build failed", "the build failed", false),
        ]
        for (transcript, expected, submit) in cases {
            guard case .tell(let match, let message, let sends) = resolve(transcript) else {
                XCTFail("\(transcript) -> \(resolve(transcript))"); continue
            }
            XCTAssertEqual(match.agent.id, "pane-jarvis", transcript)
            XCTAssertEqual(message, expected, transcript)
            XCTAssertEqual(sends, submit, transcript)
        }
    }

    func testNegativesStayDictation() {
        XCTAssertEqual(resolve("tell me about the bug"), .noAgent(query: "me"))
        XCTAssertEqual(resolve("open the file"), .noAgent(query: "the file"))
        XCTAssertEqual(resolve("refactor the parser"), .dictation("refactor the parser"))
        XCTAssertEqual(resolve("refactor the parser press enter"), .submit("refactor the parser"))
        XCTAssertEqual(resolve("press enter"), .submit(""))
        XCTAssertEqual(resolve("clear"), .cancel)
        XCTAssertEqual(resolve("tell me a joke press enter"), .noAgent(query: "me"))
    }

    func testAmbiguousNeverActs() {
        let twins = AgentNameMatcher(agents: [VoiceAgent(id: "a", name: "agent-2"), VoiceAgent(id: "b", name: "agent-3")])
        guard case .ambiguous(let choices) = VoiceCommandResolver.resolve("tell agent fix it press enter", matcher: twins) else {
            return XCTFail()
        }
        XCTAssertEqual(Set(choices.map(\.match.agent.id)), ["a", "b"])
        for choice in choices {
            XCTAssertEqual(choice.intent, .tell(message: "fix it", submit: true))
        }
    }
}

final class VoiceAgentAliasesTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "VoiceAgentAliasesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testAddRejectsBlankDuplicateAndOverLongAliases() {
        var aliases = VoiceAgentAliases()
        XCTAssertTrue(aliases.add(" the fleet ", for: "FleetUp"))
        XCTAssertFalse(aliases.add("The Fleet", for: "fleetup"))
        XCTAssertFalse(aliases.add("   ", for: "fleetup"))
        XCTAssertFalse(aliases.add(String(repeating: "a", count: VoiceAgentAliases.maxAliasLength + 1), for: "fleetup"))
        XCTAssertEqual(aliases.aliases(for: "fleetup"), ["the fleet"])
        aliases.remove("THE FLEET", for: "fleetup")
        XCTAssertEqual(aliases.byAgent, [:])
    }

    func testPersistsPerHost() {
        let defaults = defaults()
        var aliases = VoiceAgentAliases()
        aliases.add("antigravity", for: "agy")
        aliases.save(to: defaults, host: "studio:7777")
        XCTAssertEqual(VoiceAgentAliases.load(from: defaults, host: "studio:7777").aliases(for: "AGY"), ["antigravity"])
        XCTAssertEqual(VoiceAgentAliases.load(from: defaults, host: "other:7777"), VoiceAgentAliases())
        VoiceAgentAliases().save(to: defaults, host: "studio:7777")
        XCTAssertNil(defaults.object(forKey: VoiceAgentAliases.defaultsKey(host: "studio:7777")))
    }

    func testVoiceAgentsSkipArchivedAndCarryAliases() throws {
        func agent(_ object: [String: Any]) throws -> AgentInfo {
            try JSONDecoder().decode(AgentInfo.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let live = try agent(["pane_id": "p1", "name": "agy", "agent_status": "idle"])
        let archived = try agent(["pane_id": "", "terminal_id": "t-old", "name": "old", "archived": ["by": "owner"]])
        XCTAssertTrue(archived.isArchived)
        var aliases = VoiceAgentAliases()
        aliases.add("antigravity", for: "agy")
        let agents = aliases.voiceAgents(from: [live, archived])
        XCTAssertEqual(agents, [VoiceAgent(id: "p1", name: "agy", aliases: ["antigravity"])])
        XCTAssertEqual(VoiceAgentAliases.vocabulary(for: agents + agents), ["agy", "antigravity"])
    }
}
