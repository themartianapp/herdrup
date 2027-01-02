import Foundation
@testable import HerdrKit
import XCTest

/// Signing an omp agent in from its chat (jerryfane/herdr#1320).
final class AgentSignInTests: XCTestCase {
    private func decoded<T: Decodable>(_ json: String, as type: T.Type = T.self) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    private func agent(_ extra: String, pane: String = "w1:p1") throws -> AgentInfo {
        try decoded("""
            {"pane_id":"\(pane)","workspace_id":"w1","tab_id":"w1:t1","agent":"omp",\
            "agent_status":"idle","focused":false\(extra)}
            """)
    }

    private func signIn(_ state: String, id: String = "s1", provider: String = "anthropic",
                        _ extra: String = "") throws -> AgentSignIn {
        try decoded(#"{"id":"\#(id)","provider":"\#(provider)","state":"\#(state)"\#(extra)}"#)
    }

    private func refusal(_ code: String) throws -> APIError {
        try decoded(#"{"code":"\#(code)","message":"internal words"}"#)
    }

    // MARK: Which card

    func testTheCardFollowsTheReasonAndWhatTheServerCanDo() throws {
        let signedOut = try agent(#","setup_required":{"reason":"sign_in"}"#)
        XCTAssertEqual(signedOut.setupCard(canSignIn: true), .signIn)
        XCTAssertEqual(signedOut.setupCard(canSignIn: false), .terminal)
        for other in [#"{"reason":"setup"}"#, #"{"reason":"new_one"}"#, #"{"reason":7}"#, "{}"] {
            XCTAssertEqual(try agent(#","setup_required":\#(other)"#).setupCard(canSignIn: true), .terminal, other)
        }
        XCTAssertNil(try agent("").setupCard(canSignIn: true))
        XCTAssertNil(try agent(#","setup_required":null"#).setupCard(canSignIn: true))
    }

    func testAnAgentOfAnotherMachineGetsTheTerminal() throws {
        let remote = try agent(#","setup_required":{"reason":"sign_in"}"#, pane: "build/w1:p1")
        XCTAssertEqual(remote.setupCard(canSignIn: true), .terminal)
    }

    /// The card comes and goes with the events, without a new list.
    func testAStatusEventSetsAndClearsTheCard() throws {
        func event(_ extra: String) throws -> AgentLiveUpdate {
            let line = #"{"seq":1,"event":"pane.agent_status_changed","data":{"pane_id":"w1:p1","agent_status":"idle"\#(extra)}}"#
            return try XCTUnwrap(AgentStatusStreamLine.decode(line).liveUpdate)
        }
        let out = try agent("").applying(event(#","setup_required":{"reason":"sign_in"}"#), receivedAt: Date())
        XCTAssertEqual(out.setupCard(canSignIn: true), .signIn)
        XCTAssertNil(try out.applying(event(""), receivedAt: Date()).setupCard(canSignIn: true))
    }

    // MARK: The choices

    private func choices(_ providers: String) throws -> AgentSignInChoices {
        AgentSignInChoices(try decoded("{\"providers\":[\(providers)]}", as: AgentSignInOptions.self).providers)
    }

    private let usual = """
        {"id":"github-copilot","name":"GitHub Copilot","kind":"code"},
        {"id":"anthropic","name":"Anthropic (Claude Pro/Max)","kind":"browser","suggested":true},
        {"id":"openai-codex-device","name":"OpenAI Codex (device)","kind":"code","suggested":true},
        {"id":"openai-codex","name":"OpenAI Codex","kind":"browser","suggested":true},
        {"id":"google","name":"Google Gemini","kind":"key","suggested":true},
        {"id":"mistral","name":"Mistral","kind":"key"},
        {"id":"openrouter","name":"OpenRouter","kind":"browser","suggested":true}
        """

    func testTheTilesAreTheSuggestedOnesWithOneWayToChatGPT() throws {
        let choices = try choices(usual)
        XCTAssertEqual(choices.tiles.map(\.id), ["anthropic", "openai-codex-device", "google"])
        XCTAssertEqual(choices.tiles.map(\.title), ["Claude", "ChatGPT", "Google"])
        // Google goes by a key here: no plan may be promised.
        XCTAssertEqual(choices.tiles.map(\.detail), ["Pro or Max plan", "Plus or Pro plan", "With a key"])
        XCTAssertEqual(choices.othersDetail, "OpenRouter and others")
        XCTAssertEqual(choices.others.map(\.id), ["openrouter", "github-copilot", "openai-codex", "mistral"])
        XCTAssertEqual(choices.otherWay(for: "openai-codex-device"), "openai-codex")
        XCTAssertNil(choices.otherWay(for: "anthropic"))
    }

    func testOnlyWhatOmpOffersIsNamed() throws {
        let choices = try choices("""
            {"id":"openai-codex","name":"OpenAI Codex","kind":"browser","suggested":true},
            {"id":"mistral","name":"Mistral","kind":"key"}
            """)
        XCTAssertEqual(choices.tiles.map(\.title), ["ChatGPT"])
        XCTAssertEqual(choices.othersDetail, "Other services")
        XCTAssertNil(choices.otherWay(for: "openai-codex"))
    }

    func testTheSearchLooksAnywhereInTheName() throws {
        let choices = try choices(usual)
        XCTAssertEqual(choices.others(matching: " COPIlot ").map(\.id), ["github-copilot"])
        XCTAssertEqual(choices.others(matching: "chatgpt").map(\.id), ["openai-codex"])
        XCTAssertEqual(choices.others(matching: "  ").count, 4)
        XCTAssertTrue(choices.others(matching: "claude").isEmpty)
    }

    // MARK: The steps

    private func step(_ signIn: AgentSignIn) throws -> AgentSignInStep {
        var flow = AgentSignInFlow()
        let attempt = flow.start(signIn.provider)
        flow.received(signIn, attempt: attempt)
        return try XCTUnwrap(flow.step(named: "Claude"))
    }

    func testAStepComesFromItsFields() throws {
        let code = try step(signIn("waiting", """
            ,"url":"https://claude.ai/oauth","input":{"kind":"code","prompt":"Paste"},\
            "callback":{"port":54545,"path":"/callback"}
            """))
        XCTAssertEqual(code.title, "Sign in to Claude")
        XCTAssertEqual(code.page?.host, "claude.ai")
        XCTAssertEqual(code.field?.isSecret, false)
        XCTAssertEqual(code.field?.label.contains("copy its address"), true)

        let key = try step(signIn("waiting", #","input":{"kind":"key","prompt":"API key","retry":true}"#))
        XCTAssertEqual(key.title, "Add your Claude key")
        XCTAssertNil(key.page)
        XCTAssertEqual(key.field?.isSecret, true)
        XCTAssertTrue(key.wasRefused)

        let device = try step(signIn("waiting", #","url":"https://a.example","user_code":"AB-12""#))
        XCTAssertEqual(device.userCode, "AB-12")
        XCTAssertNil(device.field)

        // A kind from a later herdr still gets a field, and no answer can be empty by accident.
        let later = try step(signIn("waiting", #","input":{"kind":"passkey","prompt":"Which one?"}"#))
        XCTAssertEqual(later.field?.label, "Which one?")
        XCTAssertEqual(later.field?.allowsEmpty, false)
    }

    func testOnlyASecurePageOpens() throws {
        for url in ["http://claude.ai/x", "javascript:alert(1)", "https://", "herdr://open"] {
            XCTAssertNil(try signIn("waiting", #","url":"\#(url)""#).url, url)
        }
        for callback in [#"{"port":80,"path":"/callback"}"#, #"{"port":70000,"path":"/callback"}"#,
                         #"{"port":1455,"path":"callback"}"#] {
            XCTAssertNil(try signIn("waiting", #","callback":\#(callback)"#).callback, callback)
        }
    }

    func testTheCompanyQuestionIsAnsweredOnce() throws {
        let question = #","input":{"kind":"text","prompt":"GitHub Enterprise URL/domain"}"#
        var flow = AgentSignInFlow()
        let attempt = flow.start("github-copilot")
        flow.received(try signIn("waiting", provider: "github-copilot", question), attempt: attempt)
        XCTAssertNil(flow.step(named: "GitHub")?.field)
        XCTAssertTrue(flow.takeEmptyAnswer())
        XCTAssertFalse(flow.takeEmptyAnswer())
        // Still asked: now it is for the user, who may also leave it empty.
        XCTAssertEqual(flow.step(named: "GitHub")?.field?.allowsEmpty, true)
    }

    func testAnotherServicesTextQuestionIsForTheUser() throws {
        let question = #","input":{"kind":"text","prompt":"Your server's address"}"#
        var flow = AgentSignInFlow()
        let attempt = flow.start("ollama")
        flow.received(try signIn("waiting", provider: "ollama", question), attempt: attempt)
        XCTAssertFalse(flow.takeEmptyAnswer())
        let field = flow.step(named: "Ollama")?.field
        XCTAssertEqual(field?.label, "Your server's address")
        XCTAssertEqual(field?.allowsEmpty, true)
    }

    // MARK: What can go wrong

    func testAnAnswerForAChoiceTheUserLeftIsToldApart() throws {
        var flow = AgentSignInFlow()
        let claude = flow.start("anthropic")
        XCTAssertNil(flow.stop())
        let google = flow.start("google")
        XCTAssertFalse(flow.received(try signIn("waiting"), attempt: claude))
        XCTAssertEqual(flow.phase, .starting(provider: "google"))
        XCTAssertTrue(flow.received(try signIn("waiting", id: "s2", provider: "google"), attempt: google))
        XCTAssertEqual(flow.running?.id, "s2")
    }

    func testReopeningResumesOnlyASignInThatRuns() throws {
        var flow = AgentSignInFlow()
        flow.received(try signIn("failed", #","error":{"code":"expired"}"#), attempt: flow.attempt)
        XCTAssertEqual(flow.phase, .choosing)
        flow.received(try signIn("working"), attempt: flow.attempt)
        XCTAssertEqual(flow.running?.id, "s1")
        XCTAssertEqual(flow.stop()?.id, "s1")
        // The cancel has not reached the machine yet.
        flow.received(try signIn("waiting"), attempt: flow.attempt)
        XCTAssertEqual(flow.phase, .choosing)
    }

    func testASignInEndsInPlainWords() throws {
        for (code, problem) in [("rejected", AgentSignInProblem.rejected), ("expired", .expired),
                                ("cancelled", .cancelled), ("something", .failed)] {
            var flow = AgentSignInFlow()
            let attempt = flow.start("google")
            let failed = try signIn("failed", provider: "google", #","error":{"code":"\#(code)","detail":"HTTP 401"}"#)
            flow.received(failed, attempt: attempt)
            XCTAssertEqual(flow.phase, .failed(problem, provider: "google"), code)
            XCTAssertFalse(problem.text.contains("401"))
        }
        var gone = AgentSignInFlow()
        let attempt = gone.start("google")
        gone.received(try signIn("waiting", provider: "google"), attempt: attempt)
        gone.received(nil, attempt: attempt)
        XCTAssertEqual(gone.phase, .failed(.ended, provider: "google"))
    }

    func testAWeakConnectionKeepsTheSignIn() throws {
        var flow = AgentSignInFlow()
        let attempt = flow.start("anthropic")
        flow.received(try signIn("waiting"), attempt: attempt)
        flow.statusFailed(URLError(.timedOut), attempt: attempt)
        XCTAssertNil(flow.note)
        flow.statusFailed(URLError(.timedOut), attempt: attempt)
        XCTAssertEqual(flow.note, .unreachable)
        XCTAssertNotNil(flow.running)
        flow.received(try signIn("waiting"), attempt: attempt)
        XCTAssertNil(flow.note)

        flow.submitFailed(try refusal("invalid_request"), attempt: attempt)
        XCTAssertEqual(flow.note, .badAnswer)
        XCTAssertNotNil(flow.running)
        flow.submitFailed(try refusal("signin_input_not_expected"), attempt: attempt)
        XCTAssertNil(flow.note)
        flow.submitFailed(try refusal("signin_not_found"), attempt: attempt)
        XCTAssertEqual(flow.phase, .failed(.ended, provider: "anthropic"))
    }

    func testWhyAnAnswerFailedStaysUntilTheStepChanges() throws {
        for (error, problem) in [(try refusal("invalid_request") as Error, AgentSignInProblem.badAnswer),
                                 (URLError(.timedOut), .unreachable)] {
            var flow = AgentSignInFlow()
            let attempt = flow.start("anthropic")
            let asked = try signIn("waiting", #","input":{"kind":"code"}"#)
            flow.received(asked, attempt: attempt)
            flow.submitFailed(error, attempt: attempt)
            flow.received(asked, attempt: attempt)
            XCTAssertEqual(flow.note, problem, "a status that says nothing new keeps it")
            // A gap in the connection is told meanwhile, and takes only its own words away.
            flow.statusFailed(URLError(.timedOut), attempt: attempt)
            flow.statusFailed(URLError(.timedOut), attempt: attempt)
            XCTAssertEqual(flow.note, .unreachable)
            flow.received(asked, attempt: attempt)
            XCTAssertEqual(flow.note, problem)
            var again = flow
            again.answering()
            XCTAssertNil(again.note, "the next answer starts clean")
            flow.received(try signIn("working"), attempt: attempt)
            XCTAssertNil(flow.note)
        }
    }

    func testAPollThatWasUnderWayDoesNotReopenAFinishedSignIn() throws {
        var flow = AgentSignInFlow()
        let attempt = flow.start("anthropic")
        flow.received(try signIn("done"), attempt: attempt)
        flow.received(try signIn("working"), attempt: attempt)
        XCTAssertEqual(flow.phase, .signedIn(try signIn("done")))
        // omp never noticed: the user can start again, and the old "done" does not come back.
        flow.notTaken(attempt: attempt)
        XCTAssertEqual(flow.phase, .failed(.notTaken, provider: "anthropic"))
        flow.received(try signIn("done"), attempt: attempt)
        XCTAssertEqual(flow.phase, .failed(.notTaken, provider: "anthropic"))
    }

    /// omp signs out again later: the machine may still tell of the sign-in that worked.
    func testAFinishedSignInIsNotTakenForANewOne() throws {
        var flow = AgentSignInFlow()
        flow.received(try signIn("done"), attempt: flow.attempt)
        XCTAssertEqual(flow.finish(), "anthropic")
        flow.received(try signIn("done"), attempt: flow.attempt)
        XCTAssertEqual(flow.phase, .choosing)
        XCTAssertNil(flow.finish())
    }

    // MARK: The way back from the page

    func testOnlyTheSignInPagesReturnIsTaken() throws {
        let back = AgentSignInReturn(try XCTUnwrap(AgentSignIn.Callback(port: 54545, path: "/callback")),
                                     page: try XCTUnwrap(URL(string: "https://signin.example/go?client=1")))
        func answer(_ line: String, host: String = "localhost:54545") -> AgentSignInReturn.Answer {
            back.answer(to: "\(line)\r\nHost: \(host)\r\nAccept: */*")
        }
        XCTAssertEqual(answer("GET /callback?code=a%2Bb&state=c HTTP/1.1"),
                       .accept(address: "http://localhost:54545/callback?code=a%2Bb&state=c"))
        XCTAssertEqual(answer("GET /callback?code=a HTTP/1.1", host: "127.0.0.1:54545"),
                       .accept(address: "http://localhost:54545/callback?code=a"))
        XCTAssertEqual(answer("GET /callback/x?code=a HTTP/1.1"), .refuse(status: 404))
        XCTAssertEqual(answer("GET /favicon.ico HTTP/1.1"), .refuse(status: 404))
        XCTAssertEqual(answer("POST /callback?code=a HTTP/1.1"), .refuse(status: 405))
        XCTAssertEqual(answer("GET /callback HTTP/1.1"), .refuse(status: 400))
        XCTAssertEqual(answer("GET /callback?code=a HTTP/1.1", host: "evil.example"), .refuse(status: 400))
        XCTAssertEqual(back.answer(to: "GET /callback?code=a HTTP/1.1"), .refuse(status: 400))
        XCTAssertEqual(back.answer(to: ""), .refuse(status: 400))
    }

    func testAReturnWithoutTheOpenedPagesStateIsNotTaken() throws {
        let back = AgentSignInReturn(try XCTUnwrap(AgentSignIn.Callback(port: 54545, path: "/callback")),
                                     page: try XCTUnwrap(URL(string: "https://signin.example/go?state=a%2Db&client=1")))
        func answer(_ query: String) -> AgentSignInReturn.Answer {
            back.answer(to: "GET /callback?\(query) HTTP/1.1\r\nHost: localhost:54545")
        }
        for query in ["code=x", "code=x&state=", "code=x&state=other", "code=x&mystate=a-b"] {
            XCTAssertEqual(answer(query), .refuse(status: 404), query)
        }
        XCTAssertEqual(answer("code=x&state=a-b"),
                       .accept(address: "http://localhost:54545/callback?code=x&state=a-b"))
        XCTAssertEqual(answer("error=access_denied&state=a-b"),
                       .accept(address: "http://localhost:54545/callback?error=access_denied&state=a-b"))
    }

    // MARK: Messages that wait

    private func store() throws -> UserDefaults {
        let suite = "AgentSignInTests.\(name)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testAMessageLeavesOnceEvenWithTwoChatsOfTheSameAgent() throws {
        let defaults = try store()
        let here = WaitingMessages(machine: "m", agent: "t1", defaults: defaults)
        let there = WaitingMessages(machine: "m", agent: "t1", defaults: defaults)
        here.add(WaitingMessage(id: "a", text: "first", prompt: "first"))
        here.add(WaitingMessage(id: "b", text: "second", prompt: "second"))

        XCTAssertEqual(here.claimNext()?.id, "a")
        XCTAssertNil(there.claimNext())
        here.remove("a")
        XCTAssertEqual(there.claimNext()?.id, "b")
        there.remove("b")
        XCTAssertNil(here.claimNext())
        XCTAssertTrue(WaitingMessages(machine: "m", agent: "t2", defaults: defaults).all.isEmpty)
    }

    func testAMessageSurvivesAFailureAndAClosedApp() throws {
        let defaults = try store()
        WaitingMessages(machine: "m", agent: "t1", defaults: defaults)
            .add(WaitingMessage(id: "a", text: "hello", prompt: "hello"))

        // Refused for certain: it waits again.
        var reopened = WaitingMessages(machine: "m", agent: "t1", defaults: defaults)
        XCTAssertNotNil(reopened.claimNext())
        reopened.release("a")
        XCTAssertEqual(reopened.claimNext()?.text, "hello")

        // The app was closed in the middle of sending: kept, but never sent again by itself.
        reopened = WaitingMessages(machine: "m", agent: "t1", defaults: defaults)
        XCTAssertEqual(reopened.all.map(\.isSending), [true])
        XCTAssertNil(reopened.claimNext())
        XCTAssertEqual(reopened.claim("a")?.text, "hello")
        // Taken back: nothing is left to send.
        XCTAssertEqual(reopened.remove("a")?.text, "hello")
        XCTAssertNil(reopened.claim("a"))
    }
}
