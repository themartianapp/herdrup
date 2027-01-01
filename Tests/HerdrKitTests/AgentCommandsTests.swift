import XCTest
@testable import HerdrKit

/// omp's "/" commands (jerryfane/herdr#1321): what the list above the message box offers for a
/// text, and what sending that text does.
final class AgentCommandsTests: XCTestCase {
    private static let reply = #"""
    {"type":"agent_commands","commands":[
      {"name":"zen","description":"Hide the noise","kind":"run"},
      {"name":"review","description":"omp's own words","kind":"run","interrupts":true},
      {"name":"agents","description":"Manage agents","kind":"window"},
      {"name":"rename","description":"Rename","hint":"<title>","kind":"run"},
      {"name":"compact","description":"Compact","hint":"[focus]","options":[{"name":"remote","description":"On the server"},{"name":"soft"}],"kind":"run","interrupts":true},
      {"name":"resume","description":"Open an older chat","kind":"someday"},
      {"name":"effort","description":"Effort","kind":"thinking"},
      {"name":"model","description":"Model","kind":"models"}],
     "models":[
      {"id":"anthropic/claude-opus-5-6","name":"Opus 5.6","provider":"anthropic","provider_name":"Claude","thinking":["low","high","xhigh"]},
      {"id":"anthropic/claude-sonnet-5-5","name":"Sonnet 5.5","provider":"anthropic","provider_name":"Claude","thinking":["low"]},
      {"id":"openai/gpt-6.2-sol","name":"GPT-6.2 Sol","provider":"openai","provider_name":"ChatGPT","thinking":[]}],
     "current":{"model":"anthropic/claude-opus-5-6","thinking":"high"},"signed_in":true}
    """#

    private func list(_ json: String = AgentCommandsTests.reply) throws -> AgentCommandList {
        try JSONDecoder().decode(AgentCommandList.self, from: Data(json.utf8))
    }

    private func menu(_ text: String) throws -> AgentCommandMenu? {
        AgentCommandMenu(text: text, list: try list())
    }

    func testTheUsefulCommandsLeadWithOurWordsAndTheRestFollowAToZ() throws {
        let menu = try XCTUnwrap(menu("/"))
        XCTAssertEqual(menu.rows.map(\.title),
                       ["/model", "/effort", "/compact", "/rename", "/review", "/agents", "/resume", "/zen"])
        XCTAssertEqual(menu.rows.map(\.value), ["Opus 5.6", "High", nil, nil, nil, nil, nil, nil])
        XCTAssertEqual(menu.rows[4].detail, "Check the changes")
        XCTAssertEqual(menu.rows[7].detail, "Hide the noise")
    }

    func testTypingFiltersByStartOfTheNameThenByWhatHoldsIt() throws {
        XCTAssertEqual(try menu("/re")?.rows.map(\.id), ["rename", "review", "resume"])
        XCTAssertEqual(try menu("/MO")?.rows.map(\.id), ["model"])
        XCTAssertEqual(try menu("/room")?.rows.map(\.id), ["compact"], "our words count too")
        XCTAssertEqual(try menu("/noise")?.rows.map(\.id), ["zen"])
    }

    func testAPathASecondLineAndOrdinaryTextOpenNothing() throws {
        // Before the list is known, this alone decides whether a message is held back.
        XCTAssertFalse(AgentCommandMenu.opens(for: "/src/app.ts is broken"))
        XCTAssertTrue(AgentCommandMenu.opens(for: "/rename src/app.ts"))
        for text in ["", "hello", "/src/app.ts", "/src/app.ts is broken", "/model\nplease", " /model",
                     "/nothinglikeit", "/nothing like it"] {
            XCTAssertNil(try menu(text), text)
            if text != " /model" {
                XCTAssertNil(AgentCommandMenu.submission(of: text, list: try list()), text)
            }
        }
        XCTAssertNotNil(try menu("/rename a/b"), "only the first word decides")
    }

    func testModelStepFiltersTicksTheCurrentOneAndRunsTheChoice() throws {
        XCTAssertEqual(try menu("/mo")?.rows.first?.choice, .insert("/model "))
        let all = try XCTUnwrap(menu("/model "))
        XCTAssertEqual(all.style, .models)
        XCTAssertEqual(all.rows.map(\.title), ["Opus 5.6", "Sonnet 5.5", "GPT-6.2 Sol"])
        XCTAssertEqual(all.rows.map(\.isCurrent), [true, false, false])
        let chatGPT = try XCTUnwrap(menu("/model chatgpt"))
        XCTAssertEqual(chatGPT.rows.map(\.choice), [.run("/model openai/gpt-6.2-sol")])
        let claude = try XCTUnwrap(menu("/model 5."))
        XCTAssertEqual(claude.rows.map(\.isCurrent), [true, false], "still ticked while typing")
        let none = try XCTUnwrap(menu("/model zzz"))
        XCTAssertTrue(none.rows.isEmpty)
        XCTAssertEqual(none.notice, "No model matches")
    }

    func testEffortOffersTheCurrentModelsLevels() throws {
        let menu = try XCTUnwrap(menu("/effort "))
        XCTAssertEqual(menu.style, .levels)
        XCTAssertEqual(menu.rows.map(\.title), ["Low", "High", "Extra high"])
        XCTAssertEqual(menu.highlighted(nil)?.id, "high", "starts on the current level")
        XCTAssertEqual(menu.rows[2].choice, .run("/effort xhigh"))
        XCTAssertEqual(try self.menu("/effort extra")?.rows.map(\.id), ["xhigh"])
    }

    func testOptionsFreeTextAndPlainCommands() throws {
        XCTAssertEqual(try menu("/compact")?.rows.first?.choice, .insert("/compact "))
        let options = try XCTUnwrap(menu("/compact "))
        XCTAssertEqual(options.rows.map(\.choice),
                       [.run("/compact"), .run("/compact remote"), .run("/compact soft")],
                       "its argument may be left out")
        XCTAssertEqual(try menu("/compact the tests")?.rows, [], "own words: nothing to choose")
        XCTAssertEqual(try menu("/rename")?.rows.first?.choice, .insert("/rename "), "waits for a name")
        XCTAssertEqual(try menu("/review")?.rows.first?.choice, .run("/review"))
        XCTAssertEqual(try menu("/agents")?.rows.first?.choice, .run("/agents"))
    }

    func testArrowsWrapAndKeepTheirRowAndTabCompletes() throws {
        let menu = try XCTUnwrap(menu("/re"))
        XCTAssertEqual(menu.highlighted(nil)?.id, "rename")
        XCTAssertEqual(menu.moved(1, from: nil), "review")
        XCTAssertEqual(menu.moved(-1, from: nil), "resume")
        XCTAssertEqual(menu.moved(1, from: "resume"), "rename")
        XCTAssertEqual(menu.highlighted("gone")?.id, "rename", "a row that left the list")
        XCTAssertEqual(menu.rows.map(\.completion), ["/rename ", "/review", "/resume"])
    }

    func testSendingRunsACommandAndLeavesTheRestAMessage() throws {
        let list = try list()
        XCTAssertEqual(AgentCommandMenu.submission(of: "/rename Bakery website ", list: list),
                       .run("/rename Bakery website"))
        XCTAssertEqual(AgentCommandMenu.submission(of: "/rename", list: list), .insert("/rename "))
        XCTAssertEqual(AgentCommandMenu.submission(of: "/model", list: list), .insert("/model "))
        XCTAssertEqual(AgentCommandMenu.submission(of: "/compact", list: list), .run("/compact"))
        XCTAssertNil(AgentCommandMenu.submission(of: "/renamed it", list: list))
        XCTAssertNil(AgentCommandMenu.submission(of: "rename it", list: list))
    }

    func testAnAccountLessListAndMissingFields() throws {
        let bare = try list(#"{"commands":[{"name":"model","kind":"models"},{"name":"effort","kind":"thinking"}],"signed_in":false}"#)
        let models = try XCTUnwrap(AgentCommandMenu(text: "/model ", list: bare))
        XCTAssertEqual(models.notice, "Sign in to an AI in the terminal")
        XCTAssertNil(AgentCommandMenu(text: "/", list: bare)?.rows.first?.value)
        XCTAssertEqual(AgentCommandMenu(text: "/effort ", list: bare)?.notice, "No level to choose")
    }

    func testTheClientSendsTheContractsRequestsAndReadsTheAnswer() async throws {
        XCTAssertTrue(try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{"agent_commands":true}"#.utf8)).agentCommands)
        XCTAssertFalse(try JSONDecoder().decode(ServerCapabilities.self, from: Data("{}".utf8)).agentCommands)
        let transport = RecordingTransport(replies: [
            "agent.commands.list": #"{"id":"x","result":"# + Self.reply.replacingOccurrences(of: "\n", with: "") + "}",
            "agent.commands.run": #"{"id":"x","result":{"type":"agent_command_run","status":"done","output":"Renamed","current":{"model":"anthropic/claude-opus-5-6"}}}"#,
        ])
        let client = HerdrClient(transport: transport)
        let commands = try await client.agentCommandsList(target: "w1:p1").commands
        XCTAssertEqual(commands.count, 8)
        XCTAssertEqual(try transport.last().params["target"] as? String, "w1:p1")
        let run = try await client.agentCommandsRun(target: "w1:p1", command: "/rename Bakery website")
        XCTAssertEqual(run.status, .done)
        XCTAssertEqual(run.output, "Renamed")
        XCTAssertNil(run.current?.thinking)
        XCTAssertEqual(try transport.last().method, "agent.commands.run")
        XCTAssertEqual(try transport.last().params["command"] as? String, "/rename Bakery website")
    }
}
