import Foundation
import XCTest
@testable import HerdrKit

/// `agent.transcript` / `agent.answer` (herdr#306–#308) and the Chat view's model of an omp
/// conversation. Every fixture is synthetic.
final class AgentTranscriptDecodingTests: XCTestCase {

    private func decodePage(_ json: String) throws -> AgentTranscriptPage {
        try JSONDecoder().decode(AgentTranscriptPage.self, from: Data(json.utf8))
    }

    func testDecodesEveryEntryKindAndIgnoresUnknownOnes() throws {
        let page = try decodePage(#"""
        {"type":"agent_transcript","agent":"demo","pane_id":"w1:p1","session_id":"s1",
         "entries":[
          {"id":"u1","ts_ms":1000,"kind":"user","text":"Fix the build","author":"owner"},
          {"id":"u2","ts_ms":1001,"kind":"user","text":"Add a test","author":"guest","author_name":"sam"},
          {"id":"t1","ts_ms":1002,"kind":"thinking","text":"The linker flag is missing."},
          {"id":"s1","ts_ms":1003,"kind":"step","tool":"bash","intent":"Running the build","status":"running","detail":"make all"},
          {"id":"s2","ts_ms":1004,"kind":"step","tool":"read","status":"error"},
          {"id":"n1","ts_ms":1005,"kind":"note","source":"gitmoot","title":"Review approved","from":"reviewer","body":"LGTM"},
          {"id":"n2","ts_ms":1006,"kind":"note","source":"pager","title":"x","body":"y"},
          {"id":"p1","ts_ms":1007,"kind":"plan","items":[{"text":"Build","done":true},{"text":"Ship","done":false}]},
          {"id":"a1","ts_ms":1008,"kind":"ask","questions":[{"question":"Ship it?","options":["Yes","No"],"multi":false,"recommended":0}],"answer":["Yes"]},
          {"id":"r1","ts_ms":1009,"kind":"reply","text":"**Done.**","final":true},
          {"id":"e1","ts_ms":1010,"kind":"turn_end","status":"error","error":"rate limited"},
          {"id":"c1","ts_ms":1011,"kind":"summary","text":"Earlier messages were summarised"},
          {"id":"x1","ts_ms":1012,"kind":"hologram","text":"from the future"}
         ],
         "before":"b-cursor","after":"a-cursor",
         "pending_ask":{"id":"a2","questions":[{"question":"Merge?","options":["Yes","Not yet"],"multi":false}],"answerable":true},
         "working":{"intent":"Running the build","tool":"bash","since_ms":1003}}
        """#)

        XCTAssertEqual(page.agent, "demo")
        XCTAssertEqual(page.paneID, "w1:p1")
        XCTAssertEqual(page.sessionID, "s1")
        XCTAssertEqual(page.before, "b-cursor")
        XCTAssertEqual(page.after, "a-cursor")
        XCTAssertEqual(page.entries.map(\.kind), [
            .user(text: "Fix the build", author: .owner),
            .user(text: "Add a test", author: .guest(name: "sam")),
            .thinking(text: "The linker flag is missing."),
            .step(TranscriptStep(tool: "bash", intent: "Running the build", status: .running, detail: "make all")),
            // No intent: the tool name stands in, as the contract says the server does.
            .step(TranscriptStep(tool: "read", intent: "read", status: .error)),
            .note(TranscriptNote(source: .gitmoot, title: "Review approved", from: "reviewer", body: "LGTM")),
            // An unfamiliar note source still shows, as a generic note.
            .note(TranscriptNote(source: .other, title: "x", body: "y")),
            .plan([TranscriptPlanItem(text: "Build", done: true), TranscriptPlanItem(text: "Ship", done: false)]),
            .ask(TranscriptAsk(questions: [TranscriptQuestion(question: "Ship it?", options: ["Yes", "No"],
                                                              recommended: 0)], answer: ["Yes"])),
            .reply(text: "**Done.**", final: true),
            .turnEnd(status: .error, error: "rate limited"),
            .summary(text: "Earlier messages were summarised"),
            .unknown("hologram"),
        ])
        XCTAssertEqual(page.entries.map(\.tsMs), Array(1000...1012).map(UInt64.init))
        XCTAssertEqual(page.pendingAsk, TranscriptPendingAsk(
            id: "a2", questions: [TranscriptQuestion(question: "Merge?", options: ["Yes", "Not yet"])],
            answerable: true))
        XCTAssertEqual(page.working, TranscriptWorking(intent: "Running the build", tool: "bash", sinceMs: 1003))
    }

    func testNullCursorsAndAbsentAskDecode() throws {
        let page = try decodePage(#"""
        {"type":"agent_transcript","entries":[],"before":null,"after":"z","pending_ask":null,"working":null}
        """#)
        XCTAssertNil(page.before)
        XCTAssertNil(page.pendingAsk)
        XCTAssertNil(page.working)
        XCTAssertEqual(page.after, "z")
    }

    func testCapabilitiesDecodeTheChatFlagsAndDefaultFalse() throws {
        let on = try JSONDecoder().decode(
            ServerCapabilities.self,
            from: Data(#"{"agent_transcript":true,"agent_answer":true,"transcript_agy":true,"transcript_claude":true,"transcript_codex":true,"guest_tools":true,"fs_read_file":true,"agent_transcript_ci":true}"#.utf8)
        )
        XCTAssertTrue(on.agentTranscript)
        XCTAssertTrue(on.agentAnswer)
        XCTAssertTrue(on.transcriptAgy)
        XCTAssertTrue(on.transcriptClaude)
        XCTAssertTrue(on.transcriptCodex)
        XCTAssertTrue(on.guestTools)
        XCTAssertTrue(on.fsReadFile)
        XCTAssertTrue(on.agentTranscriptCi)
        let off = try JSONDecoder().decode(
            ServerCapabilities.self,
            from: Data(#"{"transcript_claude":false,"transcript_codex":false,"guest_tools":false,"fs_read_file":false,"agent_transcript_ci":false}"#.utf8)
        )
        XCTAssertFalse(off.transcriptClaude)
        XCTAssertFalse(off.transcriptCodex)
        XCTAssertFalse(off.guestTools)
        XCTAssertFalse(off.fsReadFile)
        XCTAssertFalse(off.agentTranscriptCi)
        let old = try JSONDecoder().decode(ServerCapabilities.self, from: Data("{}".utf8))
        XCTAssertFalse(old.agentTranscript)
        XCTAssertFalse(old.agentAnswer)
        XCTAssertFalse(old.transcriptAgy)
        XCTAssertFalse(old.transcriptClaude)
        XCTAssertFalse(old.transcriptCodex)
        XCTAssertFalse(old.guestTools)
        XCTAssertFalse(old.fsReadFile)
        XCTAssertFalse(old.agentTranscriptCi)
    }

    func testChatSupportGatesAgyOnTranscriptAgyCapability() throws {
        let ompOnly = try JSONDecoder().decode(ServerCapabilities.self,
                                               from: Data(#"{"agent_transcript":true}"#.utf8))
        let withAgy = try JSONDecoder().decode(ServerCapabilities.self,
                                               from: Data(#"{"agent_transcript":true,"transcript_agy":true}"#.utf8))
        let agyWithoutTranscript = try JSONDecoder().decode(ServerCapabilities.self,
                                                            from: Data(#"{"transcript_agy":true}"#.utf8))

        XCTAssertTrue(ompOnly.supportsChat(agentKind: "omp"))
        XCTAssertTrue(ompOnly.supportsChat(agentKind: "omp 18.2"))
        XCTAssertFalse(ompOnly.supportsChat(agentKind: "agy"))
        XCTAssertFalse(ompOnly.supportsChat(agentKind: "agy-cli"))
        XCTAssertFalse(ompOnly.supportsChat(agentKind: "claude"))

        XCTAssertTrue(withAgy.supportsChat(agentKind: "omp"))
        XCTAssertTrue(withAgy.supportsChat(agentKind: "agy"))
        XCTAssertTrue(withAgy.supportsChat(agentKind: "AGY"))
        XCTAssertTrue(withAgy.supportsChat(agentKind: "agy 1.5"))
        XCTAssertTrue(withAgy.supportsChat(agentKind: "agy-cli"))
        XCTAssertFalse(withAgy.supportsChat(agentKind: "claude"))
        XCTAssertFalse(withAgy.supportsChat(agentKind: "codex"))
        XCTAssertFalse(withAgy.supportsChat(agentKind: nil))

        XCTAssertFalse(agyWithoutTranscript.supportsChat(agentKind: "agy"))
        XCTAssertFalse(AgentChatSupport.isOmp("agy"))
        XCTAssertTrue(AgentChatSupport.isAgy("agy"))
        XCTAssertTrue(AgentChatSupport.maySupportChat("agy"))
        XCTAssertFalse(AgentChatSupport.maySupportChat("gemini"))
    }

    func testChatSupportGatesClaudeAndCodexOnCapabilities() throws {
        let older = try JSONDecoder().decode(ServerCapabilities.self,
                                             from: Data(#"{"agent_transcript":true,"transcript_agy":true}"#.utf8))
        let withClaude = try JSONDecoder().decode(ServerCapabilities.self,
                                                  from: Data(#"{"agent_transcript":true,"transcript_claude":true}"#.utf8))
        let withCodex = try JSONDecoder().decode(ServerCapabilities.self,
                                                 from: Data(#"{"agent_transcript":true,"transcript_codex":true}"#.utf8))
        let withBoth = try JSONDecoder().decode(ServerCapabilities.self,
                                                from: Data(#"{"agent_transcript":true,"transcript_claude":true,"transcript_codex":true}"#.utf8))
        let withoutBaseTranscript = try JSONDecoder().decode(ServerCapabilities.self,
                                                             from: Data(#"{"transcript_claude":true,"transcript_codex":true}"#.utf8))

        // Older servers without transcript_claude / transcript_codex keep claude & codex on Terminal.
        XCTAssertFalse(older.supportsChat(agentKind: "claude"))
        XCTAssertFalse(older.supportsChat(agentKind: "codex"))
        XCTAssertTrue(older.supportsChat(agentKind: "omp"))
        XCTAssertTrue(older.supportsChat(agentKind: "agy"))

        // transcript_claude enables Claude Code labels only.
        XCTAssertTrue(withClaude.supportsChat(agentKind: "claude"))
        XCTAssertTrue(withClaude.supportsChat(agentKind: "CLAUDE"))
        XCTAssertTrue(withClaude.supportsChat(agentKind: "claude-code"))
        XCTAssertTrue(withClaude.supportsChat(agentKind: "claude 2.1"))
        XCTAssertFalse(withClaude.supportsChat(agentKind: "codex"))
        XCTAssertFalse(withClaude.supportsChat(agentKind: "agy"))
        XCTAssertTrue(withClaude.supportsChat(agentKind: "omp"))

        // transcript_codex enables Codex labels only.
        XCTAssertTrue(withCodex.supportsChat(agentKind: "codex"))
        XCTAssertTrue(withCodex.supportsChat(agentKind: "CODEX"))
        XCTAssertTrue(withCodex.supportsChat(agentKind: "codex-cli"))
        XCTAssertTrue(withCodex.supportsChat(agentKind: "codex 0.5"))
        XCTAssertFalse(withCodex.supportsChat(agentKind: "claude"))
        XCTAssertFalse(withCodex.supportsChat(agentKind: "agy"))
        XCTAssertTrue(withCodex.supportsChat(agentKind: "omp"))

        // Both capabilities on.
        XCTAssertTrue(withBoth.supportsChat(agentKind: "claude"))
        XCTAssertTrue(withBoth.supportsChat(agentKind: "codex"))
        XCTAssertFalse(withBoth.supportsChat(agentKind: "gemini"))
        XCTAssertFalse(withBoth.supportsChat(agentKind: nil))

        // Neither works without agent_transcript.
        XCTAssertFalse(withoutBaseTranscript.supportsChat(agentKind: "claude"))
        XCTAssertFalse(withoutBaseTranscript.supportsChat(agentKind: "codex"))

        // Topics stay omp-only.
        XCTAssertFalse(AgentChatSupport.isOmp("claude"))
        XCTAssertFalse(AgentChatSupport.isOmp("codex"))
        XCTAssertTrue(AgentChatSupport.isClaude("claude"))
        XCTAssertTrue(AgentChatSupport.isCodex("codex"))
        XCTAssertTrue(AgentChatSupport.maySupportChat("claude"))
        XCTAssertTrue(AgentChatSupport.maySupportChat("codex"))

        // Model line formats claude and codex harness labels.
        let claudeModel = try JSONDecoder().decode(
            TranscriptModel.self,
            from: Data(#"{"provider":"anthropic","id":"claude-sonnet-4-6","harness":"claude","thinking_level":"high"}"#.utf8)
        )
        XCTAssertEqual(claudeModel.harness, "claude")
        XCTAssertEqual(claudeModel.label(), "claude · claude-sonnet-4-6 · high")
        XCTAssertEqual(claudeModel.accessibilityLabel(), "Model: claude, anthropic, claude-sonnet-4-6, effort high")

        let codexModel = try JSONDecoder().decode(
            TranscriptModel.self,
            from: Data(#"{"provider":"openai","id":"gpt-5-codex","harness":"codex"}"#.utf8)
        )
        XCTAssertEqual(codexModel.harness, "codex")
        XCTAssertEqual(codexModel.label(), "codex · gpt-5-codex")
        XCTAssertEqual(codexModel.accessibilityLabel(), "Model: codex, openai, gpt-5-codex")
    }

    func testDecodesSubagentsWithMissingOptionalsAndUnknownStatus() throws {
        let page = try decodePage(#"""
        {"type":"agent_transcript","entries":[],"before":null,"after":"a",
         "subagents":[
          {"id":"AppHeadReview","agent":"reviewer","label":"Review the app head","task":"Target: app\nReview",
           "status":"running","started_ms":1000,"finished_ms":null,"duration_ms":null,
           "last_intent":"Reading ChatView","last_ms":1500,"has_transcript":true},
          {"id":"DaemonHeadReview","agent":"","label":null,"task":null,"status":"completed",
           "started_ms":900,"finished_ms":1900,"duration_ms":1000,"last_intent":null,"last_ms":null,
           "has_transcript":false},
          {"id":"Later","status":"paused","started_ms":5}
         ]}
        """#)
        XCTAssertEqual(page.subagents, [
            TranscriptSubagent(id: "AppHeadReview", agent: "reviewer", label: "Review the app head",
                               task: "Target: app\nReview", status: .running, startedMs: 1000,
                               lastIntent: "Reading ChatView", lastMs: 1500, hasTranscript: true),
            TranscriptSubagent(id: "DaemonHeadReview", status: .completed, startedMs: 900,
                               finishedMs: 1900, durationMs: 1000),
            TranscriptSubagent(id: "Later", status: .unknown, startedMs: 5),
        ])
        XCTAssertEqual(page.subagents?.map(\.status.isRunning), [true, false, false])
        let without = try decodePage(#"{"type":"agent_transcript","entries":[],"before":null,"after":"a"}"#)
        XCTAssertNil(without.subagents)
    }

    func testDecodesReviewsWithMissingOptionalsAndUnknownValues() throws {
        let page = try decodePage(#"""
        {"type":"agent_transcript","entries":[],"before":null,"after":"a",
         "reviews":[
          {"run_id":"local-review-herdr-697-1","repo":"o/herdr","pull_request":697,"head_sha":"18ee953",
           "reviewer":"herdr-astra-review","model":"m","status":"running","location":"remote",
           "machine":null,"sandbox":"gitmoot-omp-review-rust-v1","requested_ms":1000,"finished_ms":null,
           "summary":null,"findings":null,"has_transcript":true},
          {"run_id":"local-review-herdrup-1-1","status":"changes_requested","location":"local",
           "machine":"host","requested_ms":900,"finished_ms":1900,"summary":"Fix it.","findings":3,
           "has_transcript":false},
          {"run_id":"later","status":"paused","location":"moon"}
         ]}
        """#)
        XCTAssertEqual(page.reviews, [
            TranscriptReview(runID: "local-review-herdr-697-1", repo: "o/herdr", pullRequest: 697,
                             headSHA: "18ee953", reviewer: "herdr-astra-review", model: "m", status: .running,
                             location: .remote, sandbox: "gitmoot-omp-review-rust-v1", requestedMs: 1000,
                             hasTranscript: true),
            TranscriptReview(runID: "local-review-herdrup-1-1", status: .changesRequested, location: .local,
                             machine: "host", requestedMs: 900, finishedMs: 1900, summary: "Fix it.", findings: 3),
            TranscriptReview(runID: "later", status: .unknown, location: .unknown, requestedMs: 0),
        ])
        XCTAssertEqual(page.reviews?.map(\.status.isPending), [true, false, false])
        XCTAssertEqual(page.reviews?.first?.id, "local-review-herdr-697-1")
        let without = try decodePage(#"{"type":"agent_transcript","entries":[],"before":null,"after":"a"}"#)
        XCTAssertNil(without.reviews)
    }

    func testModelThinkingLevelDecodesAndLabelsTheEffort() throws {
        func model(_ json: String) throws -> TranscriptModel {
            try JSONDecoder().decode(TranscriptModel.self, from: Data(json.utf8))
        }
        let plain = try model(#"{"provider":"anthropic","id":"claude-opus-5-5"}"#)
        XCTAssertNil(plain.thinkingLevel)
        XCTAssertFalse(plain.thinkingAuto)
        XCTAssertEqual(plain.label(), "claude-opus-5-5")
        XCTAssertEqual(plain.accessibilityLabel(), "Model: anthropic, claude-opus-5-5")

        let high = try model(#"{"provider":"anthropic","id":"claude-opus-5-5","thinking_level":"high"}"#)
        XCTAssertEqual(high, TranscriptModel(provider: "anthropic", id: "claude-opus-5-5", thinkingLevel: "high"))
        XCTAssertEqual(high.label(), "claude-opus-5-5 · high")
        XCTAssertEqual(high.accessibilityLabel(), "Model: anthropic, claude-opus-5-5, effort high")

        let resolved = try model(#"{"provider":"a","id":"m","thinking_level":"medium","thinking_auto":true}"#)
        XCTAssertTrue(resolved.thinkingAuto)
        XCTAssertEqual(resolved.label(), "m · medium (auto)")
        XCTAssertEqual(resolved.accessibilityLabel(), "Model: a, m, effort medium (auto)")

        let pending = try model(#"{"provider":"a","id":"m","thinking_auto":true}"#)
        XCTAssertEqual(pending.label(), "m · auto")
        XCTAssertEqual(pending.accessibilityLabel(), "Model: a, m, effort auto")

        let ompWire = try model(#"{"provider":"anthropic","id":"claude-opus-5-5","harness":"omp","thinking_level":"high"}"#)
        XCTAssertEqual(ompWire.harness, "omp")
        XCTAssertEqual(ompWire.label(), "omp · claude-opus-5-5 · high")
        XCTAssertEqual(ompWire.label(harness: "agy"), "omp · claude-opus-5-5 · high")
        XCTAssertEqual(ompWire.accessibilityLabel(), "Model: omp, anthropic, claude-opus-5-5, effort high")

        let agyWire = try model(#"{"provider":"antigravity","id":"Gemini 4 Neon","harness":"agy","thinking_level":"high"}"#)
        XCTAssertEqual(agyWire.label(), "agy · Gemini 4 Neon · high")
        XCTAssertEqual(agyWire.accessibilityLabel(), "Model: agy, antigravity, Gemini 4 Neon, effort high")

        // Fallback harness when talking to an older herdr without `model.harness`.
        XCTAssertEqual(high.label(harness: "omp"), "omp · claude-opus-5-5 · high")
        XCTAssertEqual(high.accessibilityLabel(harness: "omp"), "Model: omp, anthropic, claude-opus-5-5, effort high")
        XCTAssertEqual(plain.label(harness: "  AGY "), "agy · claude-opus-5-5")
    }
}

final class AgentTranscriptClientTests: XCTestCase {

    func testTranscriptRequestCarriesTargetCursorAndClampedLimit() async throws {
        let transport = RecordingTransport(reply: #"{"id":"x","result":{"type":"agent_transcript","entries":[],"before":null,"after":"a"}}"#)
        let client = HerdrClient(transport: transport)
        _ = try await client.agentTranscript(target: "w1:p1", before: "b7", limit: 500)
        let (method, params) = try transport.last()
        XCTAssertEqual(method, "agent.transcript")
        XCTAssertEqual(params["target"] as? String, "w1:p1")
        XCTAssertEqual(params["before"] as? String, "b7")
        XCTAssertEqual(params["limit"] as? Int, 50)
        XCTAssertNil(params["after"])
    }

    func testSubagentTranscriptRequestCarriesTheSubagentAndItsRefusalIsTyped() async throws {
        let transport = RecordingTransport(reply: #"{"id":"x","result":{"type":"agent_transcript","entries":[],"before":null,"after":"a"}}"#)
        let client = HerdrClient(transport: transport)
        _ = try await client.agentTranscript(target: "w1:p1", subagent: "AppHeadReview")
        XCTAssertEqual(try transport.last().1["subagent"] as? String, "AppHeadReview")
        _ = try await client.agentTranscript(target: "w1:p1")
        XCTAssertNil(try transport.last().1["subagent"], "the agent's own page sends no subagent")

        let refusing = HerdrClient(transport: RecordingTransport.error(code: "subagent_not_found", message: "no"))
        do {
            _ = try await refusing.agentTranscript(target: "w1:p1", subagent: "Gone")
            XCTFail("subagent_not_found should throw")
        } catch {
            XCTAssertEqual(error as? AgentTranscriptError, .subagentNotFound)
        }
    }

    func testReviewTranscriptRequestCarriesTheReviewAndItsRefusalsAreTyped() async throws {
        let reviewPong =
            #"{"id":"x","result":{"type":"pong","version":"0.9.9","protocol":22,"capabilities":{"agent_transcript":true,"agent_transcript_review":true}}}"#
        // As herdr: a review's page carries its run as the session.
        let page = #"{"id":"x","result":{"type":"agent_transcript","session_id":"local-review-herdr-697-1","entries":[],"before":null,"after":"a"}}"#
        let transport = RecordingTransport(replies: ["ping": reviewPong], otherwise: page)
        let client = HerdrClient(transport: transport)
        _ = try await client.agentTranscript(target: "w1:p1", review: "local-review-herdr-697-1")
        XCTAssertEqual(try transport.last().1["review"] as? String, "local-review-herdr-697-1")
        XCTAssertNil(try transport.last().1["subagent"])
        _ = try await client.agentTranscript(target: "w1:p1")
        XCTAssertNil(try transport.last().1["review"], "the agent's own page sends no review")

        let cases: [(String, AgentTranscriptError)] = [
            ("review_not_found", .reviewNotFound),
            ("review_unavailable", .reviewUnavailable),
        ]
        for (code, expected) in cases {
            let refusing = HerdrClient(transport: RecordingTransport(
                replies: ["ping": reviewPong], otherwise: RecordingTransport.errorReply(code: code, message: "no")))
            do {
                _ = try await refusing.agentTranscript(target: "w1:p1", review: "gone")
                XCTFail("\(code) should throw")
            } catch {
                XCTAssertEqual(error as? AgentTranscriptError, expected, code)
            }
        }
    }

    /// herdr #698: a server without `agent_transcript_review` ignores `review` and would answer
    /// with the agent's own conversation as the review's, so the request is never sent to it.
    func testReviewTranscriptNeedsAgentTranscriptReview() async throws {
        let olderPong =
            #"{"id":"x","result":{"type":"pong","version":"0.9.9","protocol":22,"capabilities":{"agent_transcript":true}}}"#
        let page = #"{"id":"x","result":{"type":"agent_transcript","entries":[],"before":null,"after":"a"}}"#
        let older = RecordingTransport(replies: ["ping": olderPong], otherwise: page)
        do {
            _ = try await HerdrClient(transport: older).agentTranscript(target: "w1:p1", review: "run-1")
            XCTFail("a server without agent_transcript_review must not be asked for a review")
        } catch {
            XCTAssertEqual(error as? AgentTranscriptError, .unsupported)
        }
        XCTAssertFalse(older.requests.contains { $0.method == "agent.transcript" })
    }

    /// herdrup#1115: herdr answers `unknown` with no finish time while its status lookup of a
    /// new request is still out; that review is not finished.
    func testAReviewIsFinishedOnlyOnAFinalStatusOrAFinishTime() {
        XCTAssertFalse(TranscriptReview(runID: "r", status: .unknown, requestedMs: 1).isFinished)
        XCTAssertTrue(TranscriptReview(runID: "r", status: .unknown, requestedMs: 1, finishedMs: 2).isFinished)
        XCTAssertFalse(TranscriptReview(runID: "r", status: .running, requestedMs: 1).isFinished)
        XCTAssertTrue(TranscriptReview(runID: "r", status: .approved, requestedMs: 1).isFinished)
    }

    /// #1121 post-merge P1: `unknown` with no finish time has not been reported by gitmoot; it
    /// may already be running, so the header counts it as pending, not queued.
    func testAnUnconfirmedReviewCountsAsPendingNotQueued() {
        let counts = TranscriptReviewCounts([
            TranscriptReview(runID: "new", status: .unknown, requestedMs: 1),
            TranscriptReview(runID: "q", status: .queued, requestedMs: 1),
            TranscriptReview(runID: "r", status: .running, requestedMs: 1),
            TranscriptReview(runID: "done", status: .approved, requestedMs: 1),
            TranscriptReview(runID: "gone", status: .unknown, requestedMs: 1, finishedMs: 2),
        ])
        XCTAssertEqual(counts.unconfirmed, 1)
        XCTAssertEqual(counts.queued, 1)
        XCTAssertEqual(counts.running, 1)
        XCTAssertEqual(counts.finished, 2)
    }

    func testTranscriptRefusalsAreTyped() async {
        let cases: [(String, String, AgentTranscriptError)] = [
            ("agent_not_found", "no agent", .agentNotFound),
            ("transcript_unsupported", "not omp", .unsupported),
            ("transcript_unavailable", "missing", .unavailable),
            ("transcript_unavailable", "the agent's session file could not be found", .conversationMissing),
            ("cursor_expired", "gone", .cursorExpired),
            ("invalid_request", "unknown variant `agent.transcript`, expected one of", .unsupported),
        ]
        for (code, message, expected) in cases {
            let client = HerdrClient(transport: RecordingTransport.error(code: code, message: message))
            do {
                _ = try await client.agentTranscript(target: "x")
                XCTFail("\(code) should throw")
            } catch {
                XCTAssertEqual(error as? AgentTranscriptError, expected, code)
            }
        }
    }

    func testAnswerSendsAskIDAndOptionAndDecodesStatus() async throws {
        let transport = RecordingTransport(reply: #"{"id":"x","result":{"type":"agent_answer","status":"sent_unconfirmed"}}"#)
        let client = HerdrClient(transport: transport)
        let status = try await client.agentAnswer(target: "w1:p1", askID: "call_9", option: "Not yet")
        XCTAssertEqual(status, .sentUnconfirmed)
        let (method, params) = try transport.last()
        XCTAssertEqual(method, "agent.answer")
        XCTAssertEqual(params["target"] as? String, "w1:p1")
        XCTAssertEqual(params["ask_id"] as? String, "call_9")
        XCTAssertEqual(params["option"] as? String, "Not yet")
    }

    func testAnswerRefusalKeepsTheServerCodeForTheTerminalFallback() async {
        let client = HerdrClient(transport: RecordingTransport.error(code: "ask_ui_not_found", message: "selector not on screen"))
        do {
            _ = try await client.agentAnswer(target: "w1:p1", askID: "a", option: "Yes")
            XCTFail("should throw")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "ask_ui_not_found")
            XCTAssertTrue(error.asksForTerminalAnswer)
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertFalse(APIError(code: "ask_not_pending", message: "").asksForTerminalAnswer)
    }
}

// MARK: - Grouping

final class TranscriptGroupingTests: XCTestCase {
    private func e(_ id: String, _ ts: UInt64, _ kind: TranscriptEntry.Kind) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: ts, kind: kind)
    }
    private func step(_ intent: String, _ status: TranscriptStepStatus = .ok) -> TranscriptEntry.Kind {
        .step(TranscriptStep(tool: "bash", intent: intent, status: status))
    }

    func testMidTaskReplySplitsWorkAndEachTurnStartsAtAUserEntry() {
        let turns = TranscriptGrouping.turns([
            e("u1", 0, .user(text: "Fix it", author: .owner)),
            e("t1", 1_000, .thinking(text: "First idea")),
            e("s1", 2_000, step("Reading the code")),
            e("t2", 3_000, .thinking(text: "  ")),
            e("r1", 4_000, .reply(text: "Found it, patching now.", final: false)),
            e("s2", 5_000, .step(TranscriptStep(tool: "edit", intent: "Patching", status: .ok))),
            e("s3", 65_000, step("Testing")),
            e("r2", 125_000, .reply(text: "Done.", final: true)),
            e("end1", 126_000, .turnEnd(status: .done, error: nil)),
            e("u2", 200_000, .user(text: "Thanks", author: .guest(name: "sam"))),
            e("r3", 201_000, .reply(text: "Any time.", final: true)),
        ])
        XCTAssertEqual(turns.map(\.id), ["u1", "u2"])
        XCTAssertEqual(turns[0].promptText, "Fix it")
        XCTAssertEqual(turns[1].promptAuthor, .guest(name: "sam"))

        let items = turns[0].items
        XCTAssertEqual(items.map(\.id), ["t1", "r1", "s2", "r2"])
        guard case .work(let first) = items[0], case .work(let second) = items[2] else {
            return XCTFail("expected work groups around the mid-task reply: \(items)")
        }
        // Empty thoughts are dropped; the steps keep omp's own intent.
        XCTAssertEqual(first.thoughts, ["First idea"])
        XCTAssertEqual(first.steps.map(\.intent), ["Reading the code"])
        XCTAssertEqual(second.steps.map(\.intent), ["Patching", "Testing"])
        // Each step row carries omp's tool name, which the chat draws before the intent.
        XCTAssertEqual(second.steps.map(\.tool), ["edit", "bash"])
        // A group's work lasts until whatever follows it.
        XCTAssertEqual(second.startMs, 5_000)
        XCTAssertEqual(second.endMs, 125_000)
        XCTAssertEqual(items[1], .reply(id: "r1", text: "Found it, patching now.", final: false))
        XCTAssertFalse(first.live || second.live)
    }

    func testRunningStepMarksOnlyTheNewestGroupLiveWhileWorking() {
        let entries = [
            e("u1", 0, .user(text: "Go", author: .owner)),
            e("s1", 1, step("Old", .running)),
            e("r1", 2, .reply(text: "Update", final: false)),
            e("s2", 3, step("Re-running the tests", .running)),
        ]
        let live = TranscriptGrouping.turns(entries, working: true)
        guard case .work(let old) = live[0].items[0], case .work(let newest) = live[0].items[2] else {
            return XCTFail("\(live)")
        }
        XCTAssertFalse(old.live)
        XCTAssertTrue(newest.live)
        XCTAssertEqual(newest.steps.last?.status, .running)

        let idle = TranscriptGrouping.turns(entries, working: false)
        guard case .work(let settled) = idle[0].items[2] else { return XCTFail() }
        XCTAssertFalse(settled.live)
    }

    func testOnlyTheNewestPlanOfATurnIsKeptWhereItArrived() {
        let turns = TranscriptGrouping.turns([
            e("u1", 0, .user(text: "Plan it", author: .owner)),
            e("p1", 1, .plan([TranscriptPlanItem(text: "A", done: false)])),
            e("r1", 2, .reply(text: "Starting", final: false)),
            e("p2", 3, .plan([TranscriptPlanItem(text: "A", done: true)])),
            e("u2", 4, .user(text: "Next", author: .owner)),
            e("p3", 5, .plan([TranscriptPlanItem(text: "B", done: false)])),
        ])
        XCTAssertEqual(turns[0].items.map(\.id), ["r1", "p2"])
        XCTAssertEqual(turns[1].items.map(\.id), ["p3"])
    }

    /// A host older than guest answers says `answerable: false` to a guest even for a
    /// question the buttons could answer; a multi-part or multi-select one is never answerable.
    func testPendingAskWithheldFromCallerOnlyForAnAnswerableShape() {
        let single = [TranscriptQuestion(question: "Merge?", options: ["Yes", "Not yet"])]
        XCTAssertTrue(TranscriptPendingAsk(id: "a", questions: single, answerable: false).isWithheldFromCaller)
        XCTAssertFalse(TranscriptPendingAsk(id: "a", questions: single, answerable: true).isWithheldFromCaller)
        for questions in [
            [TranscriptQuestion(question: "Pick", options: ["A", "B"], multi: true)],
            single + single,
            [TranscriptQuestion(question: "Name?", options: [])],
        ] {
            let ask = TranscriptPendingAsk(id: "a", questions: questions, answerable: false)
            XCTAssertFalse(ask.hasAnswerableShape)
            XCTAssertFalse(ask.isWithheldFromCaller)
        }
    }

    /// A form ask's compatibility `questions` look like one single-select question, but a
    /// form is answered with `agent.answer_form`: `answerable` false there says nothing about
    /// whether the host keeps answers for the owner.
    func testPendingFormAskIsNeverWithheldFromTheCaller() throws {
        let pending = try JSONDecoder().decode(TranscriptPendingAsk.self, from: Data(#"""
        {"id":"a1","questions":[{"question":"Where to build","options":["Preview","Apex"],"multi":false,"recommended":0}],
         "answerable":false,"form":{"intro":null,"fields":[]},"form_answerable":true}
        """#.utf8))
        XCTAssertFalse(pending.isWithheldFromCaller)
        XCTAssertFalse(pending.hasAnswerableShape)
    }

    func testAnsweredAskStaysAnsweredAndPendingAskIsMarked() {
        let question = [TranscriptQuestion(question: "Merge?", options: ["Yes", "Not yet"])]
        let pending = TranscriptPendingAsk(id: "a2", questions: question, answerable: true)
        let turns = TranscriptGrouping.turns([
            e("u1", 0, .user(text: "Go", author: .owner)),
            e("a1", 1, .ask(TranscriptAsk(questions: question, answer: ["Yes"]))),
            e("a2", 2, .ask(TranscriptAsk(questions: question, answer: nil))),
        ], pendingAsk: pending)
        XCTAssertEqual(turns[0].items, [
            .ask(id: "a1", TranscriptAsk(questions: question, answer: ["Yes"]), pending: nil),
            .ask(id: "a2", TranscriptAsk(questions: question, answer: nil), pending: pending),
        ])
    }

    /// `pending_ask` one refresh behind an answer given elsewhere: the answered entry is the
    /// one card, with no live buttons.
    func testStalePendingAskForAnAnsweredEntryAddsNoSecondCard() {
        let question = [TranscriptQuestion(question: "Merge?", options: ["Yes", "Not yet"])]
        let stale = TranscriptPendingAsk(id: "a1", questions: question, answerable: true)
        let turns = TranscriptGrouping.turns([
            e("u1", 0, .user(text: "Go", author: .owner)),
            e("a1", 1, .ask(TranscriptAsk(questions: question, answer: ["Yes"]))),
        ], pendingAsk: stale)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].items, [.ask(id: "a1", TranscriptAsk(questions: question, answer: ["Yes"]), pending: nil)])
    }

    func testPendingAskWithoutItsEntryIsAppendedToTheLastTurn() {
        let pending = TranscriptPendingAsk(
            id: "a9", questions: [TranscriptQuestion(question: "Q?", options: ["A"])], answerable: false)
        let turns = TranscriptGrouping.turns([e("u1", 0, .user(text: "Go", author: .owner))], pendingAsk: pending)
        XCTAssertEqual(turns[0].items.map(\.id), ["a9"])
    }

    func testFailedTurnsShowAndSummariesOpenAPromptlessTurnAndUnknownIsSkipped() {
        let turns = TranscriptGrouping.turns([
            e("c0", 0, .summary(text: "Earlier messages were summarised")),
            e("r0", 1, .reply(text: "Continuing", final: false)),
            e("u1", 2, .user(text: "Go", author: .owner)),
            e("x1", 3, .unknown("hologram")),
            e("end", 4, .turnEnd(status: .aborted, error: nil)),
            e("c1", 5, .summary(text: "Earlier messages were summarised")),
            e("s1", 6, step("After compaction")),
        ])
        XCTAssertEqual(turns.map(\.id), ["c0", "u1", "c1"])
        XCTAssertNil(turns[0].prompt)
        XCTAssertEqual(turns[0].items.map(\.id), ["c0", "r0"])
        XCTAssertEqual(turns[1].items, [.turnFailed(id: "end", status: .aborted, error: nil)])
        XCTAssertEqual(turns[2].items.map(\.id), ["c1", "s1"])
    }

    func testRelayDecodesAndOpensAPromptlessTurn() throws {
        let entries = try JSONDecoder().decode([TranscriptEntry].self, from: Data(#"""
        [{"id":"u1","ts_ms":0,"kind":"user","text":"Go","author":"owner"},
         {"id":"r1","ts_ms":1,"kind":"reply","text":"Done","final":true},
         {"id":"h1","ts_ms":2,"kind":"relay","from":"Inbox","direction":"to_topic","text":"Is **clause 4** final?"},
         {"id":"s1","ts_ms":3,"kind":"step","tool":"read","intent":"Reading clause 4","status":"ok"},
         {"id":"h2","ts_ms":4,"kind":"relay","from":"Trip","topic_id":"t-trip","direction":"to_inbox","text":"Booked."},
         {"id":"h3","ts_ms":5,"kind":"relay","text":"No sender","direction":"sideways"}]
        """#.utf8))
        XCTAssertEqual(entries[2].kind, .relay(TranscriptRelay(from: "Inbox", direction: .toTopic,
                                                               text: "Is **clause 4** final?")))
        guard case .relay(let toInbox) = entries[4].kind, case .relay(let odd) = entries[5].kind else {
            return XCTFail("relay entries decode as relays: \(entries)")
        }
        XCTAssertEqual(toInbox.topicID, "t-trip", "topic_id is the sending topic's")
        XCTAssertEqual(toInbox.label, "From topic Trip")
        XCTAssertEqual(odd.direction, .unknown, "an unknown direction still decodes")
        if case .relay(let fromInbox) = entries[2].kind { XCTAssertEqual(fromInbox.label, "From Inbox") }
        XCTAssertEqual(TranscriptRelay(from: "Trip", topicID: "t-trip", direction: .toTopic, text: "Hi").label,
                       "From topic Trip", "a topic handing over to another topic is named as a topic")

        let turns = TranscriptGrouping.turns(entries)
        XCTAssertEqual(turns.map(\.id), ["u1", "h1", "h2", "h3"], "each handed-over message opens a turn")
        XCTAssertNil(turns[1].prompt, "a relay is not the reader's prompt")
        XCTAssertNil(turns[1].promptText)
        XCTAssertEqual(turns[1].items.map(\.id), ["h1", "s1"], "the work it started follows it")
    }
}

// MARK: - Store paging and live merge

@MainActor
final class TranscriptStoreTests: XCTestCase {

    private static func entry(_ id: String, _ kind: String = "reply", extra: String = #""text":"x","final":false"#) -> String {
        #"{"id":"\#(id)","ts_ms":1,"kind":"\#(kind)",\#(extra)}"#
    }

    private static func page(_ entries: [String], before: String? = nil, after: String = "a",
                             session: String = "s1", working: Bool = false, pendingAsk: String? = nil,
                             resent: [String]? = nil) -> String {
        let beforeJSON = before.map { "\"\($0)\"" } ?? "null"
        let workingJSON = working ? #"{"intent":"Testing","tool":"bash","since_ms":1}"# : "null"
        let resentJSON = resent.map { #","resent":[\#($0.map { "\"\($0)\"" }.joined(separator: ","))]"# } ?? ""
        return #"{"id":"x","result":{"type":"agent_transcript","session_id":"\#(session)","entries":[\#(entries.joined(separator: ","))],"before":\#(beforeJSON),"after":"\#(after)","pending_ask":\#(pendingAsk ?? "null"),"working":\#(workingJSON)\#(resentJSON)}}"#
    }

    /// Answers `agent.transcript` from a script keyed by which cursor the request carried.
    private func scripted(_ answer: @escaping (_ params: [String: Any]) -> String) -> (HerdrClient, RecordingTransport) {
        let transport = RecordingTransport { _, params in answer(params) }
        return (HerdrClient(transport: transport), transport)
    }

    /// A capped first page can start inside a run of thoughts and steps. The older page that
    /// completes the run must not rename its row: the chat's scroll anchor and its open Thought
    /// and Steps disclosures are keyed on the work group's id (#1124 post-merge P1).
    func testAnOlderPageThatCompletesAWorkGroupKeepsItsRowID() async throws {
        func thought(_ id: String) -> String { Self.entry(id, "thinking", extra: #""text":"Thinking""#) }
        func step(_ id: String) -> String { Self.entry(id, "step", extra: #""tool":"bash","intent":"Testing","status":"ok""#) }
        let (client, _) = scripted { params in
            if params["before"] != nil {
                return Self.page([Self.entry("p1", "user", extra: #""text":"Go","author":"owner""#),
                                  thought("work-1"), step("work-2")])
            }
            return Self.page([step("work-3"), thought("work-4"),
                              Self.entry("r5", extra: #""text":"Done","final":true"#)], before: "work-3")
        }
        func works(_ store: TranscriptStore) -> [TranscriptWork] {
            store.turns.flatMap(\.items).compactMap { if case .work(let work) = $0 { return work }; return nil }
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)
        XCTAssertEqual(works(store).map(\.id), ["work-3"])
        try await store.loadOlder(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["p1", "work-1", "work-2", "work-3", "work-4", "r5"])
        let merged = works(store)
        XCTAssertEqual(merged.map(\.id), ["work-3"], "the completed run keeps the row id it was drawn under")
        XCTAssertEqual(merged.first?.steps.map(\.id), ["work-2", "work-3"])
        XCTAssertEqual(merged.first?.thoughts.count, 2)
    }

    /// #1130 post-merge P1: the kept page drew the group under `work-1`, then the live page,
    /// capped further into the same group, replaced it with `work-3`. The older page that
    /// completes the group must keep the row on screen (`work-3`), not revive the replaced id.
    func testAnOlderPageKeepsTheLiveRowIDNotOneAKeptPageDrew() async throws {
        func thought(_ id: String) -> String { Self.entry(id, "thinking", extra: #""text":"Thinking""#) }
        func step(_ id: String) -> String { Self.entry(id, "step", extra: #""tool":"bash","intent":"Testing","status":"ok""#) }
        let older = [Self.entry("p1", "user", extra: #""text":"Go","author":"owner""#), thought("work-1"), step("work-2")]
        let (client, _) = scripted { params in
            if params["before"] != nil { return Self.page(older) }
            return Self.page([step("work-3"), thought("work-4"),
                              Self.entry("r5", extra: #""text":"Done","final":true"#)], before: "work-3")
        }
        struct Envelope: Decodable { let result: AgentTranscriptPage }
        let kept = try JSONDecoder().decode(Envelope.self, from: Data(Self.page(older).utf8)).result
        func works(_ store: TranscriptStore) -> [String] {
            store.turns.flatMap(\.items).compactMap { if case .work(let work) = $0 { return work.id }; return nil }
        }
        let store = TranscriptStore(target: "agent")
        store.showCached(kept)
        XCTAssertEqual(works(store), ["work-1"])
        await store.refresh(client: client)
        XCTAssertEqual(works(store), ["work-3"], "the live page replaced the kept one")
        try await store.loadOlder(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["p1", "work-1", "work-2", "work-3", "work-4", "r5"])
        XCTAssertEqual(works(store), ["work-3"], "the row on screen keeps its id; the kept page's is gone")
    }

    func testLiveMetadataReplacesTheSnapshotWithoutOlderPagesRollingItBack() async throws {
        func metadata(_ page: String, model: String, plan: String) -> String {
            page.replacingOccurrences(of: #""result":{"#, with:
                #""result":{"model":{"provider":"test","id":"\#(model)"},"plan":\#(plan),"#)
        }
        var round = 0
        let oldPlan = Self.entry("old-plan", "plan", extra: #""items":[{"text":"Old task","done":false}]"#)
        let (client, _) = scripted { params in
            if params["before"] != nil {
                return metadata(Self.page([Self.entry("older")]), model: "old", plan: #"[{"text":"Old task","done":true}]"#)
            }
            defer { round += 1 }
            switch round {
            case 0: return metadata(Self.page([oldPlan], before: "older"), model: "first",
                                   plan: #"[{"text":"Ship","done":false,"status":"in_progress","phase":"Release"}]"#)
            case 1: return metadata(Self.page([], before: "older"), model: "selected",
                                   plan: #"[{"text":"Ship","done":false,"status":"blocked","phase":"Release","blocker":"Review"}]"#)
            default: return metadata(Self.page([]), model: "selected", plan: "[]")
            }
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)
        XCTAssertEqual(store.model?.id, "first")
        XCTAssertEqual(store.currentPlan.map(\.status), [.inProgress])
        await store.refresh(client: client)
        XCTAssertEqual(store.model?.id, "selected")
        XCTAssertEqual(store.currentPlan.map(\.status), [.blocked])
        XCTAssertEqual(store.currentPlan.first?.blocker, "Review")
        try await store.loadOlder(client: client)
        XCTAssertEqual(store.model?.id, "selected")
        XCTAssertEqual(store.currentPlan.map(\.status), [.blocked])
        await store.refresh(client: client)
        XCTAssertTrue(store.currentPlan.isEmpty, "an explicit empty snapshot must not revive an older plan")
    }

    func testSubagentsAreLiveMetadataThatOlderPagesNeverRollBack() async throws {
        func with(_ page: String, subagents: String) -> String {
            page.replacingOccurrences(of: #""result":{"#, with: #""result":{"subagents":\#(subagents),"#)
        }
        let running = #"{"id":"A","agent":"reviewer","label":"Review","status":"running","started_ms":10,"has_transcript":true}"#
        let finished = #"{"id":"A","agent":"reviewer","label":"Review","status":"completed","started_ms":10,"finished_ms":40,"duration_ms":30,"has_transcript":true}"#
        let second = #"{"id":"B","agent":"task","status":"running","started_ms":20,"last_intent":"Reading","last_ms":30}"#
        var round = 0
        let (client, _) = scripted { params in
            if params["before"] != nil {
                return with(Self.page([Self.entry("older")]), subagents: #"[{"id":"Old","status":"running","started_ms":1}]"#)
            }
            defer { round += 1 }
            switch round {
            case 0: return with(Self.page([Self.entry("r1")], before: "older"), subagents: "[\(running)]")
            case 1: return with(Self.page([], before: "older"), subagents: "[\(second),\(finished)]")
            default: return Self.page([])
            }
        }
        let store = TranscriptStore(target: "agent")
        var changes = 0
        store.onChange = { changes += 1 }
        await store.refresh(client: client)
        XCTAssertEqual(store.subagents.map(\.id), ["A"])
        XCTAssertEqual(store.subagents.first?.status, .running)
        changes = 0
        await store.refresh(client: client)
        XCTAssertEqual(store.subagents.map(\.id), ["B", "A"], "an after page replaces the list")
        XCTAssertEqual(store.subagents.map(\.status), [.running, .completed])
        XCTAssertEqual(store.subagents.last?.durationMs, 30)
        XCTAssertGreaterThan(changes, 0, "a subagent change alone must notify the view")
        try await store.loadOlder(client: client)
        XCTAssertEqual(store.subagents.map(\.id), ["B", "A"], "an older page must not roll the list back")
        await store.refresh(client: client)
        XCTAssertTrue(store.subagents.isEmpty, "a live page without subagents clears them")
    }

    func testSubagentStoreAsksForTheSubagentOnEveryPage() async throws {
        var round = 0
        let (client, transport) = scripted { params in
            if params["before"] != nil { return Self.page([Self.entry("older")]) }
            defer { round += 1 }
            return round == 0 ? Self.page([Self.entry("r1")], before: "older") : Self.page([])
        }
        let store = TranscriptStore(target: "w1:p1", subagent: "AppHeadReview")
        await store.refresh(client: client)
        XCTAssertEqual(try transport.last().params["subagent"] as? String, "AppHeadReview")
        await store.refresh(client: client)
        XCTAssertEqual(try transport.last().params["after"] as? String, "a")
        XCTAssertEqual(try transport.last().params["subagent"] as? String, "AppHeadReview")
        try await store.loadOlder(client: client)
        XCTAssertEqual(try transport.last().params["before"] as? String, "older")
        XCTAssertEqual(try transport.last().params["subagent"] as? String, "AppHeadReview")
    }

    func testOutgoingMessagesReconcileOncePerNewPromptAndAuthor() async {
        var round = 0
        let old = Self.entry("old", "user", extra: #""text":"Again","author":"owner""#)
        let guest = Self.entry("guest", "user", extra: #""text":"Again","author":"guest","author_name":"sam""#)
        let first = Self.entry("first", "user", extra: #""text":"Again","author":"owner""#)
        let second = Self.entry("second", "user", extra: #""text":"Again","author":"owner""#)
        // What the agent records: trimmed, and CRLF / CR as LF (pi trims a submitted prompt).
        let trimmed = Self.entry("trimmed", "user", extra: #""text":"hi","author":"owner""#)
        let pasted = Self.entry("pasted", "user", extra: #""text":"one\ntwo\nthree","author":"owner""#)
        let guestNewline = Self.entry("guest-newline", "user",
                                      extra: #""text":"Status?","author":"guest","author_name":"sam""#)
        let (client, _) = scripted { _ in
            defer { round += 1 }
            switch round {
            case 0: return Self.page([old])
            case 1: return Self.page([guest, first])
            case 2: return Self.page([first, second])
            default: return Self.page([trimmed, pasted, guestNewline])
            }
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)
        let firstID = store.stageOutgoing(text: "Again", author: .owner)
        let secondID = store.stageOutgoing(text: "Again", author: .owner)
        XCTAssertEqual(store.outbox.messages.map(\.id), [firstID, secondID])
        XCTAssertEqual(store.outbox.messages.map(\.state), [.sending, .sending])

        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.id), [secondID])
        XCTAssertEqual(store.outbox.recordedPromptIDs, ["first"])
        await store.refresh(client: client)
        XCTAssertTrue(store.outbox.messages.isEmpty)
        XCTAssertEqual(store.outbox.recordedPromptIDs, ["first", "second"])
        XCTAssertEqual(store.turns.map(\.id), ["old", "guest", "first", "second"])

        let spaced = store.stageOutgoing(text: "hi ", author: .owner)
        let crlf = store.stageOutgoing(text: "\r\none\r\ntwo\rthree", author: .owner)
        let guestSend = store.stageOutgoing(text: "Status?\n", author: .guest(name: "sam"))
        store.updateOutgoing(spaced, state: .submitted, wireText: "hi ")
        XCTAssertEqual(store.outbox.messages.map(\.id), [spaced, crlf, guestSend])
        await store.refresh(client: client)
        XCTAssertTrue(store.outbox.messages.isEmpty,
                      "a trailing space, CRLF and a guest's trailing newline must not leave a pending duplicate")
        XCTAssertEqual(store.outbox.recordedPromptIDs, ["first", "second", "trimmed", "pasted", "guest-newline"])
    }

    /// A placeholder never stays pending: a minute after its request returned, or once
    /// the agent finishes a turn for a later prompt, it reads "Not seen in chat". It still
    /// goes away if its prompt shows up after all.
    func testUnmatchedSendIsDemotedAfterAMinuteOrALaterTurn() async {
        var clock = Date(timeIntervalSince1970: 1_000)
        var pages: [String] = [
            Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)]),
            Self.page([]),
            Self.page([]),
            Self.page([Self.entry("late", "user", extra: #""text":"Ship it","author":"owner""#)]),
        ]
        let (client, _) = scripted { _ in pages.isEmpty ? Self.page([]) : pages.removeFirst() }
        let store = TranscriptStore(target: "agent", now: { clock })
        await store.refresh(client: client)

        let returned = store.stageOutgoing(text: "Ship it", author: .owner)
        let uploading = store.stageOutgoing(text: "With files", author: .owner)
        store.updateOutgoing(returned, state: .unconfirmed)
        clock += 59
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.unconfirmed, .sending])
        clock += 1
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.notSeen, .sending],
                       "a minute after the request returned it stops reading as pending; a send still in flight does not")
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.id), [uploading], "a late record still removes the demoted placeholder")
        XCTAssertEqual(store.outbox.recordedPromptIDs, ["late"])
    }

    func testUnmatchedSendIsDemotedWhenTheAgentFinishesALaterTurn() async {
        let clock = Date(timeIntervalSince1970: 1_000)
        let end = #""status":"done""#
        var pages: [String] = [
            Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)]),
            // The turn that was running when the sends went out ends: they may be queued.
            Self.page([Self.entry("old-end", "turn_end", extra: end)]),
            // A prompt neither send matches is recorded, then its turn ends.
            Self.page([Self.entry("other", "user", extra: #""text":"Something else","author":"owner""#),
                       Self.entry("other-reply", "reply", extra: #""text":"Done.","final":true"#)]),
            Self.page([Self.entry("other-end", "turn_end", extra: end)]),
        ]
        let (client, _) = scripted { _ in pages.isEmpty ? Self.page([]) : pages.removeFirst() }
        let store = TranscriptStore(target: "agent", now: { clock })
        await store.refresh(client: client)
        let queued = store.stageOutgoing(text: "Deploy", author: .owner)
        store.updateOutgoing(queued, state: .submitted)
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.submitted],
                       "the end of a turn that began before the send must not demote it")
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.submitted])
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.notSeen],
                       "the agent finished a later turn without recording this prompt")
    }

    /// A queued follow-up sent during a >60 s working turn must not be falsely demoted to
    /// `.notSeen` while the agent is still working, and gets a full unseen window after the
    /// turn finishes. If refreshes start failing, the clock still runs so nothing stays stuck.
    func testUnmatchedSendIsNotDemotedWhileAgentIsWorkingForOverAMinute() async {
        var clock = Date(timeIntervalSince1970: 1_000)
        var pages: [String] = [
            Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)], working: true),
            Self.page([], working: true),
            Self.page([], working: true),
            Self.page([], working: false),
            Self.page([], working: false),
            Self.page([], working: false),
        ]
        let (client, _) = scripted { _ in pages.isEmpty ? Self.page([]) : pages.removeFirst() }
        let store = TranscriptStore(target: "agent", now: { clock })
        await store.refresh(client: client)

        let followup = store.stageOutgoing(text: "Also run tests", author: .owner)
        store.updateOutgoing(followup, state: .submitted)

        clock += 65
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.submitted],
                       "active working turn >60 s must pause the unseen clock instead of demoting")

        clock += 65 // 130 s total while still working
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.submitted],
                       "still working at 2+ minutes must not demote")

        // Turn finishes: agent becomes idle. The 60 s unseen window begins on this transition.
        clock += 5
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.submitted],
                       "becoming idle after a long turn must not demote immediately")

        clock += 59 // 59 s since observed working -> idle transition
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.submitted])

        clock += 1 // 60 s since observed working -> idle transition
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.notSeen],
                       "a full minute after becoming idle without recording still demotes")

        // If refreshes fail while `working` was last seen true, don't freeze pending forever.
        let failing = HerdrClient(transport: RecordingTransport.error(code: "transcript_unavailable", message: "offline"))
        let store2 = TranscriptStore(target: "agent", now: { clock })
        let (seedClient, _) = scripted { _ in Self.page([], working: true) }
        await store2.refresh(client: seedClient)
        let id2 = store2.stageOutgoing(text: "Ping", author: .owner)
        store2.updateOutgoing(id2, state: .submitted)
        clock += 60
        await store2.refresh(client: failing)
        XCTAssertEqual(store2.outbox.messages.map(\.state), [.notSeen],
                       "failing refreshes must not treat stale working state as active")
    }

    /// Issue #1031: a working sample followed by a 5-minute background/polling gap and one
    /// idle sample must start the 60 s unseen window at that observed working -> idle
    /// transition rather than immediately demoting on the first idle sample.
    func testPollingGapWorkingToIdleTransitionStartsFullUnseenWindow() async {
        var clock = Date(timeIntervalSince1970: 2_000)
        var pages: [String] = [
            Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)], working: true),
            Self.page([], working: true),
            Self.page([], working: false),
            Self.page([], working: false),
            Self.page([], working: false),
        ]
        let (client, _) = scripted { _ in pages.isEmpty ? Self.page([]) : pages.removeFirst() }
        let store = TranscriptStore(target: "agent", now: { clock })
        await store.refresh(client: client)

        let id = store.stageOutgoing(text: "Follow up", author: .owner)
        store.updateOutgoing(id, state: .submitted)

        clock += 5
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.submitted])

        // 5-minute polling gap (app backgrounded or user in another pane), then first idle sample.
        clock += 300
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.submitted],
                       "first idle refresh after a polling gap must start the post-turn grace window, not demote immediately")

        clock += 59
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.submitted],
                       "still within 60 s of the observed working -> idle transition")

        clock += 1
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.notSeen],
                       "demotes 60 s after the observed working -> idle transition")
    }

    /// By default (`requireSnapshot: true`), `prepareOutgoing` refuses when the initial
    /// transcript load fails and marks `.notDelivered`, preserving snapshot-gated delivery
    /// receipts for Guest Chat and Topics (#853).
    func testPrepareOutgoingDefaultsToRequiringSnapshot() async {
        let failing = HerdrClient(transport: RecordingTransport.error(code: "transcript_unavailable", message: "busy"))

        let guestOrTopicStore = TranscriptStore(target: "agent")
        let id = guestOrTopicStore.stageOutgoing(text: "Guest message", author: .guest(name: "sam"))
        let allowed = await guestOrTopicStore.prepareOutgoing(id, client: failing)
        XCTAssertFalse(allowed, "default prepareOutgoing must remain snapshot-gated so Guest Chat & Topics keep receipts")
        XCTAssertFalse(guestOrTopicStore.hasSnapshot)
        XCTAssertEqual(guestOrTopicStore.outbox.messages.count, 1)
        if case .notDelivered = guestOrTopicStore.outbox.messages.first?.state {
            // expected
        } else {
            XCTFail("expected .notDelivered when snapshot is required, got \(String(describing: guestOrTopicStore.outbox.messages.first?.state))")
        }
    }

    /// Owner Chat explicitly opts into `requireSnapshot: false`: a failed initial load
    /// discards the un-baselined optimistic bubble and returns `true`, without ever marking
    /// the discarded ID as positively matched even if a valid empty snapshot loads later.
    func testPrepareOutgoingOwnerFallbackDiscardsWithoutMarkingMatched() async {
        let failing = HerdrClient(transport: RecordingTransport.error(code: "transcript_unavailable", message: "busy"))
        let (recovered, _) = scripted { _ in Self.page([]) }

        let ownerStore = TranscriptStore(target: "agent")
        let id = ownerStore.stageOutgoing(text: "Ship it", author: .owner)
        let allowed = await ownerStore.prepareOutgoing(id, client: failing, requireSnapshot: false)
        XCTAssertTrue(allowed, "owner Chat send must proceed even when initial transcript load failed")
        XCTAssertTrue(ownerStore.outbox.messages.isEmpty,
                      "un-baselined optimistic bubble should be discarded rather than left stuck")
        XCTAssertFalse(ownerStore.isOutgoingMatched(id),
                       "discarding an un-baselined bubble must never mark it matched")

        // Transcript recovers with a valid empty snapshot while the prompt is in flight.
        await ownerStore.refresh(client: recovered)
        XCTAssertTrue(ownerStore.hasSnapshot)
        XCTAssertFalse(ownerStore.isOutgoingMatched(id),
                       "recovering an empty snapshot must not pretend the discarded send matched")
    }

    /// `isOutgoingMatched` flips true ONLY when `TranscriptOutbox.reconcile` positively
    /// matches the bubble against a real user entry in the transcript — never on session
    /// rollover or discard.
    func testOutgoingMatchedTracksOnlyPositiveTranscriptReconciliation() async {
        var round = 0
        let (client, _) = scripted { _ in
            defer { round += 1 }
            switch round {
            case 0: return Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)], session: "s1")
            case 1: return Self.page([Self.entry("matched", "user", extra: #""text":"Run build","author":"owner""#)], session: "s1")
            default: return Self.page([Self.entry("new-session", "user", extra: #""text":"Other","author":"owner""#)], session: "s2")
            }
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)

        let matchedID = store.stageOutgoing(text: "Run build", author: .owner)
        let rolledID = store.stageOutgoing(text: "Other", author: .owner)
        XCTAssertFalse(store.isOutgoingMatched(matchedID))
        XCTAssertFalse(store.isOutgoingMatched(rolledID))

        await store.refresh(client: client)
        XCTAssertTrue(store.isOutgoingMatched(matchedID), "positive transcript reconciliation marks the outgoing ID matched")
        XCTAssertFalse(store.isOutgoingMatched(rolledID))

        // Session rollover moves `rolledID` to `.previousSession` without matching it.
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.first(where: { $0.id == rolledID })?.state, .previousSession)
        XCTAssertFalse(store.isOutgoingMatched(rolledID), "session rollover must never mark an outgoing ID matched")
    }

    /// P1 fix (#1035 follow-up): a staged attachment bubble carries only its plain caption
    /// while files upload. An unrelated plain-text owner prompt with the same caption must NOT
    /// match it or mark `isOutgoingMatched(id)` true before the actual Gram-encoded wire
    /// payload is handed off, so `leftInComposer` / `Press Enter` is never suppressed.
    func testStagedAttachmentBubbleDoesNotMatchPlainCaptionBeforeWirePayload() async {
        let gramPayload = GramAttachmentPrompt.text(
            "Continue",
            delivered: [.init(name: "spec.pdf", isImage: false, messageID: "gp-42")]
        )
        let escapedPayload = gramPayload
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        var round = 0
        let (client, _) = scripted { _ in
            defer { round += 1 }
            switch round {
            case 0:
                return Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)])
            case 1:
                // An unrelated plain-text owner "Continue" arrives while the attachment uploads.
                return Self.page([Self.entry("plain-continue", "user", extra: #""text":"Continue","author":"owner""#)])
            case 2:
                return Self.page([])
            default:
                return Self.page([Self.entry("gram-continue", "user", extra: #""text":"\#(escapedPayload)","author":"owner""#)])
            }
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)

        let attachment = TranscriptAttachment(id: "att-1", name: "spec.pdf", isImage: false, messageID: nil)
        let id = store.stageOutgoing(text: "Continue", author: .owner, files: [attachment])

        // Poll during attachment upload sees an unrelated plain-text "Continue".
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.id), [id],
                       "staged attachment bubble must stay unmatched while files upload")
        XCTAssertFalse(store.isOutgoingMatched(id),
                       "plain-text caption must not mark an uploading attachment bubble matched")

        // Files finish uploading and actual Gram wire payload is handed off, then daemon
        // returns agent_prompt_unsubmitted (.unconfirmed).
        store.updateOutgoing(id, state: .sending, wireText: gramPayload)
        store.updateOutgoing(id, state: .unconfirmed)
        await store.refresh(client: client)
        XCTAssertFalse(store.isOutgoingMatched(id),
                       "unsubmitted attachment prompt must remain unmatched so Press Enter stays available")
        XCTAssertEqual(store.outbox.messages.map(\.id), [id])

        // Once the real Gram-encoded attachment prompt lands in the transcript, it matches.
        await store.refresh(client: client)
        XCTAssertTrue(store.isOutgoingMatched(id),
                      "actual Gram-encoded attachment prompt must positively match after handoff")
        XCTAssertTrue(store.outbox.messages.isEmpty)
    }

    /// Transport that holds round `holdRound` open via continuations so tests can deterministically
    /// enqueue a second `TranscriptStore.refresh` on the MainActor and prove coalescing.
    private final class CoalescedBatchTransport: HerdrTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var pages: [String]
        private let fallback: String
        private let holdRound: Int
        private var round = 0
        private var enteredHeld: CheckedContinuation<Void, Never>?
        private var releaseHeld: CheckedContinuation<Void, Never>?
        private var didEnterHeld = false

        init(pages: [String], fallback: String, holdRound: Int = 1) {
            self.pages = pages
            self.fallback = fallback
            self.holdRound = holdRound
        }

        var roundsCompleted: Int { lock.withLock { round } }

        func waitForHeldRound() async {
            await withCheckedContinuation { cont in
                lock.lock()
                if didEnterHeld {
                    lock.unlock()
                    cont.resume()
                } else {
                    enteredHeld = cont
                    lock.unlock()
                }
            }
        }

        func resumeHeldRound() {
            lock.lock()
            let cont = releaseHeld
            releaseHeld = nil
            lock.unlock()
            cont?.resume()
        }

        func roundTrip(_ requestLine: String) async throws -> String {
            let (currentRound, reply): (Int, String) = lock.withLock {
                defer { round += 1 }
                let r = round
                let p = pages.isEmpty ? fallback : pages.removeFirst()
                return (r, p)
            }
            if currentRound == holdRound {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    lock.lock()
                    didEnterHeld = true
                    releaseHeld = cont
                    let waiter = enteredHeld
                    enteredHeld = nil
                    lock.unlock()
                    waiter?.resume()
                }
            }
            return reply
        }

        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    /// Issue #1036: coalesced refreshes inside a single `TranscriptStore.refresh` batch that
    /// observe a live working page followed by a live idle page must process `demoteUnseen`
    /// per applied page so the working -> idle transition starts a full 60 s grace window
    /// rather than immediately demoting an aged send to `.notSeen`.
    func testCoalescedWorkingToIdleRefreshPreservesUnseenGraceWindow() async {
        var clock = Date(timeIntervalSince1970: 3_000)
        let transport = CoalescedBatchTransport(pages: [
            Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)], working: false),
            Self.page([], working: true),   // Round 1 (held): live working page
            Self.page([], working: false),  // Round 2 (coalesced): live idle page
            Self.page([], working: false),  // +59 s after transition
            Self.page([], working: false),  // +60 s after transition
        ], fallback: Self.page([]))
        let client = HerdrClient(transport: transport)
        let store = TranscriptStore(target: "agent", now: { clock })
        await store.refresh(client: client)

        let id = store.stageOutgoing(text: "Check logs", author: .owner)
        store.updateOutgoing(id, state: .submitted)

        // Age past 60 s, then run a coalesced working -> idle batch.
        clock += 70
        let first = Task { @MainActor in await store.refresh(client: client) }
        await transport.waitForHeldRound()
        // Deterministic MainActor handshake: `second` signals immediately before entering
        // `store.refresh` synchronously on MainActor, so by the time this test resumes,
        // `second` has already set `refreshAgain = true` and suspended in `refreshWaiters`.
        var second: Task<Void, Never>!
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            second = Task { @MainActor in
                entered.resume()
                await store.refresh(client: client)
            }
        }
        transport.resumeHeldRound()
        await first.value
        XCTAssertEqual(transport.roundsCompleted, 3, "round 2 must have coalesced inside first's refresh batch")
        await second.value

        XCTAssertEqual(store.outbox.messages.map(\.state), [.submitted],
                       "coalesced working -> idle batch must observe working first and start a fresh 60 s grace window")

        clock += 59
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.submitted])

        clock += 1
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.notSeen],
                       "demotes 60 s after the coalesced working -> idle transition")
    }

    /// Issue #1039: a transient failure on round 1 of a coalesced batch followed by a live
    /// working page on round 2 must NOT prematurely demote an aged pending send to `.notSeen`.
    /// When every round in a batch fails, bounded 60 s expiry still demotes once after the batch.
    func testCoalescedFailedThenWorkingRefreshDoesNotDemoteToNotSeen() async {
        var clock = Date(timeIntervalSince1970: 4_000)
        let transport = CoalescedBatchTransport(pages: [
            Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)], working: false),
            RecordingTransport.errorReply(code: "transcript_unavailable", message: "transient"), // Round 1 (held): fails
            Self.page([], working: true), // Round 2 (coalesced): live working page
        ], fallback: Self.page([], working: true))
        let client = HerdrClient(transport: transport)
        let store = TranscriptStore(target: "agent", now: { clock })
        await store.refresh(client: client)

        let id = store.stageOutgoing(text: "Deploy after tests", author: .owner)
        store.updateOutgoing(id, state: .submitted)

        clock += 70
        let first = Task { @MainActor in await store.refresh(client: client) }
        await transport.waitForHeldRound()
        var second: Task<Void, Never>!
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            second = Task { @MainActor in
                entered.resume()
                await store.refresh(client: client)
            }
        }
        transport.resumeHeldRound()
        await first.value
        XCTAssertEqual(transport.roundsCompleted, 3, "round 2 must have coalesced inside first's refresh batch")
        await second.value

        XCTAssertTrue(store.isWorking)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.submitted],
                       "transient failure before a coalesced live working page must not demote to .notSeen")

        // When no live page arrives in a batch, bounded expiry still demotes after 60 s.
        let alwaysFailing = HerdrClient(transport: RecordingTransport.error(code: "transcript_unavailable", message: "down"))
        clock += 60
        await store.refresh(client: alwaysFailing)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.notSeen],
                       "an all-failing batch past 60 s still demotes")
    }

    /// P1 #2 (#1040 follow-up): when a pane rolls over from session A to session B before
    /// session A's delayed `agent_prompt_unsubmitted` (or `.submitted`) reply arrives,
    /// `updateOutgoing` must NEVER overwrite `.previousSession`, and `canRecoverUnsubmitted`
    /// must remain `false` (even if the follow-up reload or a subsequent refresh fails) so
    /// `Press Enter` is never armed against the replacement session.
    func testDelayedUpdateDoesNotOverwritePreviousSessionOrArmRecovery() async {
        // Case 1: Full rollover (`after` sees session-B, `reload` loads session-B), followed by
        // delayed receipts and a subsequent failed refresh.
        var round = 0
        let (client, _) = scripted { _ in
            defer { round += 1 }
            switch round {
            case 0:
                return Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)], session: "session-A")
            case 1, 2:
                return Self.page([], session: "session-B")
            default:
                return RecordingTransport.errorReply(code: "transcript_unavailable", message: "transient")
            }
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)
        let id = store.stageOutgoing(text: "Continue", author: .owner)

        // Pane rolls over from session-A to session-B while the RPC is still in flight.
        await store.refresh(client: client)
        XCTAssertEqual(store.sessionID, "session-B")
        XCTAssertEqual(store.outbox.messages.map(\.state), [.previousSession])

        // Delayed RPC rejections/receipts from session-A arrive after rollover.
        store.updateOutgoing(id, state: .unconfirmed)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.previousSession],
                       "delayed .unconfirmed receipt must never overwrite .previousSession")
        XCTAssertFalse(store.canRecoverUnsubmitted(id),
                       "rolled-over bubble must never arm Press Enter against a replacement session")

        store.updateOutgoing(id, state: .submitted)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.previousSession],
                       "delayed .submitted receipt must never overwrite .previousSession")

        // A failed refresh afterwards must still keep recovery disabled.
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.state), [.previousSession])
        XCTAssertFalse(store.canRecoverUnsubmitted(id))

        // Case 2: `after` observes session-B, then the follow-up `reload` fails transiently.
        var partialRound = 0
        let (partialClient, _) = scripted { _ in
            defer { partialRound += 1 }
            switch partialRound {
            case 0:
                return Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)], session: "session-A")
            case 1:
                return Self.page([], session: "session-B")
            default:
                return RecordingTransport.errorReply(code: "transcript_unavailable", message: "transient")
            }
        }
        let partialStore = TranscriptStore(target: "agent")
        await partialStore.refresh(client: partialClient)
        let partialID = partialStore.stageOutgoing(text: "Continue", author: .owner)
        await partialStore.refresh(client: partialClient)
        XCTAssertEqual(partialStore.outbox.messages.map(\.state), [.previousSession],
                       "observing a new session on after must mark older outbox entries .previousSession even if reload fails")
        partialStore.updateOutgoing(partialID, state: .unconfirmed)
        XCTAssertEqual(partialStore.outbox.messages.map(\.state), [.previousSession])
        XCTAssertFalse(partialStore.canRecoverUnsubmitted(partialID))
    }

    /// P1 #1 (#1040 follow-up): if the real submission (or a same-text entry) already consumed
    /// the original outgoing bubble before a late `agent_prompt_unsubmitted` arrives,
    /// `updateOutgoing` does not recreate a bubble and `canRecoverUnsubmitted` returns `false`,
    /// directing the reader to Terminal instead of arming a stale `Press Enter` button.
    func testConsumedBubbleCannotArmRecoveryOnLateUnsubmittedReceipt() async {
        var round = 0
        let (client, _) = scripted { _ in
            defer { round += 1 }
            switch round {
            case 0:
                return Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)])
            default:
                return Self.page([Self.entry("real-submit", "user", extra: #""text":"Continue","author":"owner""#)])
            }
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)

        let id = store.stageOutgoing(text: "Continue", author: .owner)
        await store.refresh(client: client)
        XCTAssertTrue(store.isOutgoingMatched(id))
        XCTAssertTrue(store.outbox.messages.isEmpty)

        // Late `agent_prompt_unsubmitted` arrives after the bubble was already matched.
        store.updateOutgoing(id, state: .unconfirmed)
        XCTAssertTrue(store.outbox.messages.isEmpty, "late receipt must not re-create a consumed bubble")
        XCTAssertFalse(store.canRecoverUnsubmitted(id),
                       "already-consumed bubble must never re-arm Press Enter")
    }

    /// Single store query (`canRecoverUnsubmitted`) is true ONLY while the original same-session
    /// baselined, wire-ready bubble is actively `.unconfirmed`, and flips to `false` once matched,
    /// demoted to `.notSeen`, updated to `.submitted`, rolled over to `.previousSession`, or `nil`.
    func testCanRecoverUnsubmittedTracksSameSessionUnconfirmedLifecycle() async {
        var clock = Date(timeIntervalSince1970: 5_000)
        var round = 0
        let (client, _) = scripted { _ in
            defer { round += 1 }
            switch round {
            case 0:
                return Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)], session: "s1")
            case 1:
                return Self.page([], session: "s1")
            case 2:
                return Self.page([Self.entry("landed", "user", extra: #""text":"Run tests","author":"owner""#)], session: "s1")
            case 3:
                return Self.page([], session: "s1")
            default:
                return Self.page([], session: "s2")
            }
        }
        let store = TranscriptStore(target: "agent", now: { clock })
        XCTAssertFalse(store.canRecoverUnsubmitted(nil))
        await store.refresh(client: client)

        // 1. Normal text send: .sending (false) -> .unconfirmed (true) -> reconciled (false).
        let id1 = store.stageOutgoing(text: "Run tests", author: .owner)
        XCTAssertFalse(store.canRecoverUnsubmitted(id1), ".sending is not yet unconfirmed")
        store.updateOutgoing(id1, state: .unconfirmed)
        XCTAssertTrue(store.canRecoverUnsubmitted(id1), "active same-session .unconfirmed bubble allows recovery")

        await store.refresh(client: client) // empty poll
        XCTAssertTrue(store.canRecoverUnsubmitted(id1))

        await store.refresh(client: client) // real submission lands
        XCTAssertTrue(store.isOutgoingMatched(id1))
        XCTAssertFalse(store.canRecoverUnsubmitted(id1), "matched bubble must disarm recovery")

        // 2. Attachment send: not wire-ready while uploading -> wire-ready + .unconfirmed (true) -> demoted (false).
        let file = TranscriptAttachment(id: "f1", name: "shot.png", isImage: true, messageID: nil)
        let id2 = store.stageOutgoing(text: "See shot", author: .owner, files: [file])
        store.updateOutgoing(id2, state: .unconfirmed)
        XCTAssertFalse(store.canRecoverUnsubmitted(id2), "uploading attachment without wire payload cannot arm recovery")
        let wire = GramAttachmentPrompt.text(
            "See shot",
            delivered: [.init(name: "shot.png", isImage: true, messageID: "gram-42")]
        )
        store.updateOutgoing(id2, state: .unconfirmed, wireText: wire)
        XCTAssertTrue(store.canRecoverUnsubmitted(id2))
        XCTAssertEqual(store.outbox.messages.first(where: { $0.id == id2 })?.files.first?.messageID, "gram-42")

        clock += 61
        await store.refresh(client: client) // demotes to .notSeen
        XCTAssertEqual(store.outbox.messages.first(where: { $0.id == id2 })?.state, .notSeen)
        XCTAssertFalse(store.canRecoverUnsubmitted(id2), "demoted .notSeen bubble must disarm recovery")

        // 3. Same-session .unconfirmed bubble rolled into session s2 flips to false.
        let id3 = store.stageOutgoing(text: "Hold on", author: .owner)
        store.updateOutgoing(id3, state: .unconfirmed)
        XCTAssertTrue(store.canRecoverUnsubmitted(id3))
        await store.refresh(client: client) // session rollover to s2
        XCTAssertEqual(store.outbox.messages.first(where: { $0.id == id3 })?.state, .previousSession)
        XCTAssertFalse(store.canRecoverUnsubmitted(id3), "session rollover must disarm recovery")

        // 4. Cold/unloaded store without snapshot cannot arm recovery.
        let unloaded = TranscriptStore(target: "agent")
        let coldID = unloaded.stageOutgoing(text: "Cold", author: .owner)
        unloaded.updateOutgoing(coldID, state: .unconfirmed)
        XCTAssertFalse(unloaded.canRecoverUnsubmitted(coldID), "unbaselined bubble must never arm recovery")
    }

    /// P1 fix (#1042 follow-up): `herdr` reports a cross-session cursor as `cursor_expired`
    /// rather than a successful page naming session B. Invalidate recovery synchronously on
    /// `cursor_expired` before awaiting `reload` so already-armed notices disarm immediately,
    /// late `agent_prompt_unsubmitted` receipts after a failed `reload` cannot arm `Press Enter`,
    /// and recovery stays disabled until a live newest-page reload establishes a fresh boundary.
    func testCursorExpiredInvalidatesRecoveryBeforeFailedReloadAndOnLateReceipt() async {
        var round = 0
        let (client, _) = scripted { params in
            defer { round += 1 }
            switch round {
            case 0:
                return Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)],
                                 after: "a1", session: "session-A")
            case 1:
                // Session rolled to B: `herdr` rejects session-A's `after` cursor.
                return RecordingTransport.errorReply(code: "cursor_expired", message: "cursor expired")
            case 2:
                // Follow-up newest-page reload fails transiently.
                return RecordingTransport.errorReply(code: "transcript_unavailable", message: "transient")
            case 3:
                // Next poll still rejects the stale cursor before reload succeeds.
                if params["after"] != nil {
                    return RecordingTransport.errorReply(code: "cursor_expired", message: "cursor expired")
                }
                return Self.page([], after: "b1", session: "session-B")
            default:
                return Self.page([], after: "b1", session: "session-B")
            }
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)

        let armedID = store.stageOutgoing(text: "Already armed", author: .owner)
        store.updateOutgoing(armedID, state: .unconfirmed)
        XCTAssertTrue(store.canRecoverUnsubmitted(armedID))

        let lateID = store.stageOutgoing(text: "Continue", author: .owner)
        let messagesBeforeExpiry = store.outbox.messages
        var changesObservedAfterInvalidation = 0
        store.onChange = {
            if !store.canRecoverUnsubmitted(armedID) {
                changesObservedAfterInvalidation += 1
            }
        }

        // `cursor_expired` -> failed newest-page reload.
        await store.refresh(client: client)
        XCTAssertNotEqual(store.outbox.messages, messagesBeforeExpiry,
                          "outbox messages must change so SwiftUI .onChange(of: chatModel.outgoing) disarms Press Enter")
        XCTAssertGreaterThan(changesObservedAfterInvalidation, 0,
                             "onChange must fire once recovery is invalidated on cursor_expired")
        XCTAssertFalse(store.canRecoverUnsubmitted(armedID),
                       "already-armed Press Enter must disarm immediately on cursor_expired even if reload fails")

        // Late `agent_prompt_unsubmitted` for session-A's in-flight send must NOT arm Press Enter.
        store.updateOutgoing(lateID, state: .unconfirmed)
        XCTAssertFalse(store.canRecoverUnsubmitted(lateID),
                       "late .unconfirmed receipt after cursor_expired + failed reload must never arm Press Enter")

        // A send staged while the cursor baseline is still expired also cannot arm Press Enter.
        let duringExpiredID = store.stageOutgoing(text: "During outage", author: .owner)
        store.updateOutgoing(duringExpiredID, state: .unconfirmed)
        XCTAssertFalse(store.canRecoverUnsubmitted(duringExpiredID),
                       "recovery must stay disabled until a live page establishes a fresh boundary")

        // Once a live newest-page reload succeeds for session-B, old entries stay disarmed and
        // fresh session-B sends can arm recovery normally.
        await store.refresh(client: client)
        XCTAssertEqual(store.sessionID, "session-B")
        XCTAssertFalse(store.canRecoverUnsubmitted(armedID))
        XCTAssertFalse(store.canRecoverUnsubmitted(lateID))
        XCTAssertFalse(store.canRecoverUnsubmitted(duringExpiredID))

        let sessionBID = store.stageOutgoing(text: "Fresh in B", author: .owner)
        store.updateOutgoing(sessionBID, state: .unconfirmed)
        XCTAssertTrue(store.canRecoverUnsubmitted(sessionBID),
                      "sends staged after a live reload establishes a valid boundary must recover normally")
    }

    /// #1470: pin that `cursor_expired` discards `afterCursor` before awaiting `reload`,
    /// so even if `reload` fails transiently, the next `refresh` requests a fresh newest
    /// page instead of sending the expired cursor again.
    func testCursorExpiredDiscardsOldCursorAcrossFailedReload() async {
        var round = 0
        var sentAfterOnPostFailurePoll: String?
        let (client, _) = scripted { params in
            defer { round += 1 }
            switch round {
            case 0:
                return Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)],
                                 after: "a1", session: "session-A")
            case 1:
                return RecordingTransport.errorReply(code: "cursor_expired", message: "cursor expired")
            case 2:
                return RecordingTransport.errorReply(code: "transcript_unavailable", message: "transient")
            case 3:
                sentAfterOnPostFailurePoll = params["after"] as? String
                if params["after"] != nil {
                    return RecordingTransport.errorReply(code: "cursor_expired", message: "cursor expired")
                }
                return Self.page([], after: "b1", session: "session-B")
            default:
                return Self.page([], after: "b1", session: "session-B")
            }
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)

        // Round 1: cursor_expired -> Round 2: failed reload.
        await store.refresh(client: client)
        XCTAssertEqual(round, 3)

        // Round 3: next refresh must NOT send the expired cursor `"a1"` again.
        await store.refresh(client: client)
        XCTAssertNil(sentAfterOnPostFailurePoll,
                     "expired cursor must be discarded so the next poll requests a newest page without `after`")
        XCTAssertEqual(round, 4, "recovery poll must reload in one RPC without hitting cursor_expired again")
        XCTAssertEqual(store.sessionID, "session-B")
    }

    /// Invalidating recovery on `cursor_expired` must NOT clear `baselineReady`: if the follow-up
    /// newest-page reload succeeds in the same session and contains the user's prompt, ordinary
    /// transcript reconciliation must still match and remove the outgoing bubble.
    func testSameSessionCursorExpiredStillReconcilesMatchingBubbleOnReload() async {
        var round = 0
        let (client, _) = scripted { _ in
            defer { round += 1 }
            switch round {
            case 0:
                return Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)],
                                 after: "a1", session: "session-A")
            case 1:
                return RecordingTransport.errorReply(code: "cursor_expired", message: "cursor expired")
            default:
                return Self.page([
                    Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#),
                    Self.entry("landed", "user", extra: #""text":"Same session","author":"owner""#),
                ], after: "a2", session: "session-A")
            }
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)

        let id = store.stageOutgoing(text: "Same session", author: .owner)
        store.updateOutgoing(id, state: .unconfirmed)
        XCTAssertTrue(store.canRecoverUnsubmitted(id))

        await store.refresh(client: client)
        XCTAssertTrue(store.isOutgoingMatched(id),
                      "same-session reload after cursor_expired must still reconcile matching bubbles")
        XCTAssertTrue(store.outbox.messages.isEmpty)
        XCTAssertFalse(store.canRecoverUnsubmitted(id))
    }

    /// P1 fix (#1049 follow-up): two pending sends with the same normalized text cannot safely
    /// keep inline `Press Enter` armed because FIFO reconciliation assigns a single echo to the
    /// older send, leaving the newer send `.unconfirmed`. Staging a same-text peer immediately
    /// invalidates recovery on both (notifying SwiftUI via `onChange`), keeps recovery disarmed
    /// after a single echo consumes the older send, and leaves distinct-text sends (or retries
    /// after `.notDelivered`) recoverable.
    func testSameTextPendingSendsInvalidateUnsubmittedRecoveryWhileDistinctSendsStayRecoverable() async {
        var clock = Date(timeIntervalSince1970: 8_000)
        var round = 0
        let (client, _) = scripted { _ in
            defer { round += 1 }
            switch round {
            case 0:
                return Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)],
                                 after: "a1", session: "session-A")
            case 1:
                // Single echo arrives for "Run tests" (e.g., s2 submitted from another terminal).
                return Self.page([Self.entry("echo-1", "user", extra: #""text":"Run tests","author":"owner""#)],
                                 after: "a2", session: "session-A")
            default:
                return Self.page([], after: "a3", session: "session-A")
            }
        }
        let store = TranscriptStore(target: "agent", now: { clock })
        await store.refresh(client: client)

        // First send armed as .unconfirmed.
        let s1 = store.stageOutgoing(text: "Run tests", author: .owner)
        store.updateOutgoing(s1, state: .unconfirmed)
        XCTAssertTrue(store.canRecoverUnsubmitted(s1))

        let messagesBeforeDuplicate = store.outbox.messages
        var disarmedOnChange = 0
        store.onChange = {
            if !store.canRecoverUnsubmitted(s1) {
                disarmedOnChange += 1
            }
        }

        // Second send with same normalized text (leading/trailing whitespace + CRLF) disarms both.
        let s2 = store.stageOutgoing(text: "  Run tests\r\n", author: .owner)
        XCTAssertNotEqual(store.outbox.messages, messagesBeforeDuplicate,
                          "outbox messages must change so SwiftUI .onChange(of: chatModel.outgoing) disarms Press Enter")
        XCTAssertGreaterThan(disarmedOnChange, 0,
                             "onChange must fire when staging a same-text peer invalidates recovery")
        XCTAssertFalse(store.canRecoverUnsubmitted(s1),
                       "older same-text pending send must disarm recovery once a duplicate is staged")

        store.updateOutgoing(s2, state: .unconfirmed)
        XCTAssertFalse(store.canRecoverUnsubmitted(s2),
                       "newer same-text send must not arm Press Enter while an identical send is pending")

        // Single echo matches s1 (FIFO); s2 remains .unconfirmed but must stay disarmed.
        await store.refresh(client: client)
        XCTAssertTrue(store.isOutgoingMatched(s1))
        XCTAssertEqual(store.outbox.messages.first(where: { $0.id == s2 })?.state, .unconfirmed)
        XCTAssertFalse(store.canRecoverUnsubmitted(s2),
                       "after a single echo consumes s1, s2 must not keep Press Enter armed")

        // A third same-text send while s2 is still pending also stays disarmed.
        let s3 = store.stageOutgoing(text: "Run tests", author: .owner)
        store.updateOutgoing(s3, state: .unconfirmed)
        XCTAssertFalse(store.canRecoverUnsubmitted(s3),
                       "a third same-text send against an already-invalidated peer must also stay disarmed")

        // Two distinct-text sends still arm recovery normally.
        let d1 = store.stageOutgoing(text: "Check logs", author: .owner)
        let d2 = store.stageOutgoing(text: "Ship it", author: .owner)
        store.updateOutgoing(d1, state: .unconfirmed)
        store.updateOutgoing(d2, state: .unconfirmed)
        XCTAssertTrue(store.canRecoverUnsubmitted(d1))
        XCTAssertTrue(store.canRecoverUnsubmitted(d2))

        // A prior `.notDelivered` send cannot match in reconcile, so retrying the same text recovers.
        let failedID = store.stageOutgoing(text: "Retry me", author: .owner)
        store.updateOutgoing(failedID, state: .notDelivered("offline"))
        let retryID = store.stageOutgoing(text: "Retry me", author: .owner)
        store.updateOutgoing(retryID, state: .unconfirmed)
        XCTAssertTrue(store.canRecoverUnsubmitted(retryID),
                      "a failed .notDelivered bubble cannot steal an echo and must not block retry recovery")

        // A prior `.notSeen` send CAN still match in reconcile, so a same-text follow-up stays disarmed.
        let agedID = store.stageOutgoing(text: "Timed out", author: .owner)
        store.updateOutgoing(agedID, state: .unconfirmed)
        clock += 61
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.first(where: { $0.id == agedID })?.state, .notSeen)
        let afterAgedID = store.stageOutgoing(text: "Timed out", author: .owner)
        store.updateOutgoing(afterAgedID, state: .unconfirmed)
        XCTAssertFalse(store.canRecoverUnsubmitted(afterAgedID),
                       "a .notSeen bubble still participates in reconciliation and must invalidate same-text recovery")
    }

    /// Attachment sends only learn their final wire payload in `markWireReady`: uploading a second
    /// attachment with the same caption must not prematurely disarm an armed attachment send while
    /// distinct Gram payloads keep both recoverable, whereas an identical final `wireText` must
    /// immediately invalidate recovery on both peers.
    func testMarkWireReadySameTextAmbiguityInvalidatesBothAttachmentRecoveryPaths() async {
        let (client, _) = scripted { _ in
            Self.page([Self.entry("old", "user", extra: #""text":"Earlier","author":"owner""#)],
                      after: "a1", session: "session-A")
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)

        let file1 = TranscriptAttachment(id: "f1", name: "shot.png", isImage: true, messageID: nil)
        let a1 = store.stageOutgoing(text: "See shot", author: .owner, files: [file1])
        let wire1 = GramAttachmentPrompt.text(
            "See shot",
            delivered: [.init(name: "shot.png", isImage: true, messageID: "gram-1")]
        )
        store.updateOutgoing(a1, state: .unconfirmed, wireText: wire1)
        XCTAssertTrue(store.canRecoverUnsubmitted(a1))

        // Staging a second attachment with the same caption before upload completes does not disarm a1.
        let file2 = TranscriptAttachment(id: "f2", name: "shot2.png", isImage: true, messageID: nil)
        let a2 = store.stageOutgoing(text: "See shot", author: .owner, files: [file2])
        XCTAssertTrue(store.canRecoverUnsubmitted(a1),
                      "uploading attachment without final wireText must not prematurely disarm a1")

        // Distinct final wire payload keeps both a1 and a2 recoverable.
        let wire2 = GramAttachmentPrompt.text(
            "See shot",
            delivered: [.init(name: "shot2.png", isImage: true, messageID: "gram-2")]
        )
        store.updateOutgoing(a2, state: .unconfirmed, wireText: wire2)
        XCTAssertTrue(store.canRecoverUnsubmitted(a1))
        XCTAssertTrue(store.canRecoverUnsubmitted(a2))

        // An attachment whose final wireText matches a1 invalidates both a1 and a3, leaving a2 intact.
        let file3 = TranscriptAttachment(id: "f3", name: "shot.png", isImage: true, messageID: nil)
        let a3 = store.stageOutgoing(text: "See shot", author: .owner, files: [file3])
        var disarmedOnChange = 0
        store.onChange = {
            if !store.canRecoverUnsubmitted(a1) {
                disarmedOnChange += 1
            }
        }
        store.updateOutgoing(a3, state: .unconfirmed, wireText: wire1)
        XCTAssertGreaterThan(disarmedOnChange, 0)
        XCTAssertFalse(store.canRecoverUnsubmitted(a1),
                       "markWireReady conflict must immediately disarm the older matching attachment send")
        XCTAssertFalse(store.canRecoverUnsubmitted(a3),
                       "markWireReady conflict must keep the newly ready duplicate disarmed")
        XCTAssertTrue(store.canRecoverUnsubmitted(a2),
                      "distinct attachment wireText must remain recoverable")
    }

    func testFirstPageCannotConsumeAnOutgoingMessageBeforeItsSendBoundary() async {
        var round = 0
        let (client, _) = scripted { _ in
            defer { round += 1 }
            let id = round == 0 ? "old" : "new"
            return Self.page([Self.entry(id, "user", extra: #""text":"Again","author":"owner""#)])
        }
        let store = TranscriptStore(target: "agent")
        let id = store.stageOutgoing(text: "Again", author: .owner)
        let prepared = await store.prepareOutgoing(id, client: client)
        XCTAssertTrue(prepared)
        XCTAssertEqual(store.outbox.messages.map(\.id), [id])
        XCTAssertTrue(store.outbox.recordedPromptIDs.isEmpty)
        await store.refresh(client: client)
        XCTAssertTrue(store.outbox.messages.isEmpty)
        XCTAssertEqual(store.outbox.recordedPromptIDs, ["new"])
    }

    func testLoadingOlderHistoryDoesNotAcknowledgeANewSend() async throws {
        let old = Self.entry("older", "user", extra: #""text":"Again","author":"owner""#)
        let (client, _) = scripted { params in
            if params["before"] != nil { return Self.page([old]) }
            if params["after"] != nil { return Self.page([Self.entry("reply")]) }
            return Self.page([Self.entry("current")], before: "older-page")
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)
        let id = store.stageOutgoing(text: "Again", author: .owner)
        try await store.loadOlder(client: client)
        await store.refresh(client: client)
        XCTAssertEqual(store.outbox.messages.map(\.id), [id])
        XCTAssertEqual(store.outbox.messages.first?.state, .sending)
        XCTAssertTrue(store.outbox.recordedPromptIDs.isEmpty)
    }

    /// The change that shows an older page must already have "Load older" re-enabled;
    /// otherwise a reader (or UI test) that taps again as soon as the page appears hits a
    /// still-disabled button and the next page never loads.
    func testOlderPageIsPublishedWithLoadingAlreadyFinished() async throws {
        let (client, _) = scripted { params in
            switch params["before"] as? String {
            case "page-2": return Self.page([Self.entry("p2")], before: "page-3")
            case "page-3": return Self.page([Self.entry("p3")])
            default: return Self.page([Self.entry("p1")], before: "page-2")
            }
        }
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)
        var loadingWhenPageAppeared: [Bool] = []
        store.onChange = {
            if store.entries.contains(where: { $0.id == "p2" }), loadingWhenPageAppeared.isEmpty {
                loadingWhenPageAppeared.append(store.loadingOlder)
            }
        }
        try await store.loadOlder(client: client)
        XCTAssertEqual(loadingWhenPageAppeared, [false])
        try await store.loadOlder(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["p3", "p2", "p1"])
        XCTAssertFalse(store.hasOlder)
        XCTAssertFalse(store.loadingOlder)
    }

    func testRefusedAndPreviousSessionMessagesAreNotMatchedToOtherPrompts() throws {
        func page(_ id: String, session: String) throws -> AgentTranscriptPage {
            struct Envelope: Decodable { let result: AgentTranscriptPage }
            return try JSONDecoder().decode(Envelope.self, from: Data(Self.page([
                Self.entry(id, "user", extra: #""text":"Again","author":"owner""#)
            ], session: session).utf8)).result
        }
        let store = TranscriptStore(target: "agent")
        store.applyNewest(try page("old", session: "a"))
        let refused = store.stageOutgoing(text: "Again", author: .owner)
        store.updateOutgoing(refused, state: .notDelivered("Agent is asking a question."))
        store.mergeAfter(try page("other-device", session: "a"))
        XCTAssertEqual(store.outbox.messages.first?.state, .notDelivered("Agent is asking a question."))

        let uncertain = store.stageOutgoing(text: "Again", author: .owner)
        store.updateOutgoing(uncertain, state: .unconfirmed)
        store.applyNewest(try page("replacement", session: "b"))
        XCTAssertEqual(store.outbox.messages.first(where: { $0.id == uncertain })?.state, .previousSession)
        XCTAssertFalse(store.outbox.recordedPromptIDs.contains("replacement"))
        let current = store.stageOutgoing(text: "Again", author: .owner)
        store.mergeAfter(try page("current-session", session: "b"))
        XCTAssertFalse(store.outbox.messages.contains(where: { $0.id == current }))
        XCTAssertTrue(store.outbox.messages.contains(where: { $0.id == uncertain }))
        XCTAssertEqual(store.outbox.recordedPromptIDs, ["current-session"])
    }

    func testOlderPagesPrependWithoutDuplicatesAndStopAtTheStart() async throws {
        let (client, transport) = scripted { params in
            switch params["before"] as? String {
            case nil: return Self.page([Self.entry("u3", "user", extra: #""text":"c""#), Self.entry("r3")], before: "c2")
            // The older page overlaps the loaded one by an entry; it must not repeat.
            case "c2": return Self.page([Self.entry("u2", "user", extra: #""text":"b""#), Self.entry("r2"), Self.entry("u3", "user", extra: #""text":"c""#)], before: "c1")
            default: return Self.page([Self.entry("u1", "user", extra: #""text":"a""#)], before: nil)
            }
        }
        let store = TranscriptStore(target: "w1:p1")
        await store.refresh(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["u3", "r3"])
        XCTAssertTrue(store.hasOlder)

        try await store.loadOlder(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["u2", "r2", "u3", "r3"])
        try await store.loadOlder(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["u1", "u2", "r2", "u3", "r3"])
        XCTAssertFalse(store.hasOlder)
        XCTAssertEqual(store.turns.map(\.id), ["u1", "u2", "u3"])

        // Nothing older: no request is made.
        let sent = transport.requestLines.count
        let added = try await store.loadOlder(client: client)
        XCTAssertFalse(added)
        XCTAssertEqual(transport.requestLines.count, sent)
        // The newest page is a few turns, so a long session's chat draws at once; the reader
        // scrolls up for more, a full page at a time.
        XCTAssertEqual(transport.requests.compactMap { $0.params["limit"] as? Int }, [5, 20, 20])
    }

    func testLoadOlderReportsWhetherNewEntriesWereMerged() async throws {
        let (client, _) = scripted { params in
            switch params["before"] as? String {
            case nil: return Self.page([Self.entry("u2", "user", extra: #""text":"b""#), Self.entry("r2")], before: "c2")
            // Duplicate-only older page: merges zero entries and must return false so the view
            // does not claim an anchor restore.
            case "c2": return Self.page([Self.entry("u2", "user", extra: #""text":"b""#)], before: "c1")
            default: return Self.page([Self.entry("u1", "user", extra: #""text":"a""#)], before: nil)
            }
        }
        let store = TranscriptStore(target: "w1:p1")
        await store.refresh(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["u2", "r2"])

        let duplicateAdded = try await store.loadOlder(client: client)
        XCTAssertFalse(duplicateAdded)
        XCTAssertEqual(store.entries.map(\.id), ["u2", "r2"])

        let freshAdded = try await store.loadOlder(client: client)
        XCTAssertTrue(freshAdded)
        XCTAssertEqual(store.entries.map(\.id), ["u1", "u2", "r2"])
    }

    /// #897: `loadOlder` keeps its `Bool` as a storage result while `beforeMerge` lets callers
    /// measure the visible change caused by applying the page right at the merge (rather than
    /// across the network wait), so non-rendering entries (`turn_end` with no open work, unknown
    /// kinds) do not look like visible row insertions.
    func testLoadOlderBeforeMergeMeasuresVisibleChangeAtMerge() async throws {
        let (client, _) = scripted { params in
            switch params["before"] as? String {
            case nil:
                return Self.page([Self.entry("u2", "user", extra: #""text":"b""#), Self.entry("r2")], before: "c2")
            case "c2":
                // Non-rendering entries: stored in `entries` (returns true), zero visible turn change.
                return Self.page([
                    Self.entry("e0", "turn_end", extra: #""status":"done""#),
                    Self.entry("x0", "hologram", extra: #""text":"future""#),
                ], before: "c1")
            default:
                return Self.page([Self.entry("u1", "user", extra: #""text":"a""#)], before: nil)
            }
        }
        let store = TranscriptStore(target: "w1:p1")
        await store.refresh(client: client)

        @MainActor final class Snapshot { var turns: [TranscriptTurn]? }

        let beforeNonVisible = Snapshot()
        let storedNonVisible = try await store.loadOlder(client: client) {
            beforeNonVisible.turns = store.turns
        }
        XCTAssertTrue(storedNonVisible, "storage Bool remains true when non-rendering entries were stored")
        XCTAssertEqual(beforeNonVisible.turns, store.turns, "applying turn_end(done)+unknown produces zero visible change")

        let beforeVisible = Snapshot()
        let storedVisible = try await store.loadOlder(client: client) {
            beforeVisible.turns = store.turns
        }
        XCTAssertTrue(storedVisible)
        XCTAssertNotEqual(beforeVisible.turns, store.turns, "applying a real older turn changes visible turns at the merge")
        XCTAssertEqual(store.turns.map(\.id), ["u1", "u2"])
    }

    func testNewestPageAsksForFiveTurnsAndOlderPagesForTwenty() async throws {
        let (client, transport) = scripted { params in
            params["before"] == nil
                ? Self.page([Self.entry("u2", "user", extra: #""text":"b""#)], before: "c1")
                : Self.page([Self.entry("u1", "user", extra: #""text":"a""#)])
        }
        let store = TranscriptStore(target: "w1:p1")
        await store.refresh(client: client)
        try await store.loadOlder(client: client)
        XCTAssertEqual(TranscriptStore.newestPageTurns, 5)
        XCTAssertEqual(transport.requests.map { $0.params["limit"] as? Int }, [5, 20])
        XCTAssertEqual(transport.requests.last?.params["before"] as? String, "c1")
    }

    func testARefreshThatBringsNothingNewDoesNotNotify() async {
        var round = 0
        let (client, _) = scripted { params in
            if params["after"] == nil {
                return Self.page([Self.entry("u1", "user", extra: #""text":"go""#), Self.entry("r1")], after: "a1")
            }
            round += 1
            // Round 1 is empty; round 2 re-sends the reply unchanged; round 3 changes it.
            switch round {
            case 1: return Self.page([], after: "a1")
            case 2: return Self.page([Self.entry("r1")], after: "a2")
            default: return Self.page([Self.entry("r1", extra: #""text":"y","final":true"#)], after: "a3")
            }
        }
        let store = TranscriptStore(target: "w1:p1")
        var changes = 0
        store.onChange = { changes += 1 }
        await store.refresh(client: client)
        XCTAssertEqual(changes, 1, "the first page is drawn")
        let turns = store.turns

        await store.refresh(client: client)
        XCTAssertEqual(changes, 1, "an empty refresh must not redraw the chat")
        await store.refresh(client: client)
        XCTAssertEqual(changes, 1, "re-sent, unchanged entries must not redraw the chat")
        XCTAssertEqual(store.turns, turns, "the turns are stable across refreshes that change nothing")

        await store.refresh(client: client)
        XCTAssertEqual(changes, 2, "a changed entry redraws")
        XCTAssertNotEqual(store.turns, turns)
    }

    func testAReloadThatBringsBackTheSamePageDoesNotNotify() throws {
        func page(_ text: String) throws -> AgentTranscriptPage {
            struct Envelope: Decodable { let result: AgentTranscriptPage }
            return try JSONDecoder().decode(Envelope.self, from: Data(Self.page([
                Self.entry("u1", "user", extra: #""text":"go""#),
                Self.entry("r1", extra: #""text":"\#(text)","final":true"#)
            ], before: "c1").utf8)).result
        }
        let store = TranscriptStore(target: "w1:p1")
        var changes = 0
        store.onChange = { changes += 1 }
        store.applyNewest(try page("done"))
        XCTAssertEqual(changes, 1)
        let turns = store.turns
        store.applyNewest(try page("done"))
        XCTAssertEqual(changes, 1, "the same page again must not redraw the chat")
        XCTAssertEqual(store.turns, turns)
        store.applyNewest(try page("changed"))
        XCTAssertEqual(changes, 2)
    }

    func testAfterRefreshReplacesChangedEntriesInPlaceAndAppendsNewOnes() async throws {
        let running = Self.entry("s1", "step", extra: #""tool":"bash","intent":"Testing","status":"running""#)
        let finished = Self.entry("s1", "step", extra: #""tool":"bash","intent":"Testing","status":"ok""#)
        var round = 0
        let (client, transport) = scripted { params in
            if params["after"] == nil {
                return Self.page([Self.entry("u1", "user", extra: #""text":"go""#), running], after: "a1", working: true)
            }
            round += 1
            // The step finished and a reply followed; the server re-sends the step.
            return round == 1
                ? Self.page([finished, Self.entry("r1", extra: #""text":"Done","final":true"#)], after: "a2")
                : Self.page([], after: "a2")
        }
        let store = TranscriptStore(target: "w1:p1")
        await store.refresh(client: client)
        XCTAssertTrue(store.isWorking)

        await store.refresh(client: client)
        XCTAssertEqual(transport.requests.last?.params["after"] as? String, "a1")
        XCTAssertEqual(store.entries.map(\.id), ["u1", "s1", "r1"])
        XCTAssertEqual(store.entries[1].kind, .step(TranscriptStep(tool: "bash", intent: "Testing", status: .ok)))
        XCTAssertFalse(store.isWorking)

        // An empty refresh keeps everything and advances to the newest cursor.
        await store.refresh(client: client)
        XCTAssertEqual(transport.requests.last?.params["after"] as? String, "a2")
        XCTAssertEqual(store.entries.map(\.id), ["u1", "s1", "r1"])
    }

    func testExpiredCursorOrNewSessionReloadsTheNewestPage() async {
        var newest = 0
        let (client, _) = scripted { params in
            if params["after"] == nil {
                newest += 1
                return newest == 1
                    ? Self.page([Self.entry("old")], after: "a1")
                    : Self.page([Self.entry("fresh")], after: "b1", session: newest == 2 ? "s1" : "s2")
            }
            if params["after"] as? String == "a1" {
                return RecordingTransport.errorReply(code: "cursor_expired", message: "gone")
            }
            return Self.page([Self.entry("other")], after: "c1", session: "s9")
        }
        let store = TranscriptStore(target: "w1:p1")
        await store.refresh(client: client)
        await store.refresh(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["fresh"])
        // A refresh answering for a different session id means omp started over.
        await store.refresh(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["fresh"])
        XCTAssertEqual(store.sessionID, "s2")
    }

    /// Captured 2026-11-15 from a live host (herdr 0.9.5) for a long-running orchestrator
    /// shared with a guest; ids and timestamps are real, text is replaced. When the pane's
    /// remembered non-owner prompts change (here: the guest's new prompt was delivered), the
    /// `after` page re-sends every earlier user entry now marked `origin: "other"`, back to
    /// the start of the session. The chat appended the ones it had not loaded after the
    /// newest turn: a wall of the guest's old prompts with no replies, until a reopen.
    func testAfterPageResendingOlderMarkedPromptsDoesNotAppendThemAfterTheNewestTurn() async throws {
        func user(_ id: String, _ ms: UInt64, _ text: String, guest: Bool) -> String {
            let origin = guest ? #","origin":"other""# : ""
            return #"{"id":"\#(id)","ts_ms":\#(ms),"kind":"user","text":"\#(text)","author":"\#(guest ? "guest" : "owner")"\#(origin)}"#
        }
        func reply(_ id: String, _ ms: UInt64, _ text: String) -> String {
            #"{"id":"\#(id)","ts_ms":\#(ms),"kind":"reply","text":"\#(text)","final":true}"#
        }
        func end(_ id: String, _ ms: UInt64) -> String { #"{"id":"\#(id)","ts_ms":\#(ms),"kind":"turn_end","status":"done"}"# }
        let newest = [
            user("a7902a04", 1_794_753_108_363, "Send the latest file again", guest: false),
            reply("c2592b34:reply", 1_794_753_112_999, "Sent."),
            end("c2592b34:end", 1_794_753_115_998),
            user("bcf1ae30", 1_794_753_889_379, "Comments should stay visible", guest: true),
            reply("b46a7d09:reply", 1_794_753_900_013, "Added."),
            end("b46a7d09:end", 1_794_753_904_047),
        ]
        let resent = [
            user("abe83412", 1_794_665_461_081, "Proposals v7: my comments", guest: true),
            user("f505eb3c", 1_794_674_624_471, "When will it be ready?", guest: true),
            user("23cbfb00", 1_794_735_060_803, "I received the email", guest: true),
            user("bcf1ae30", 1_794_753_889_379, "Comments should stay visible", guest: true),
        ]
        let appended = [
            user("b2f25ccb", 1_794_754_423_482, "Tell me when it is ready", guest: true),
            #"{"id":"2db84f2f:thinking","ts_ms":1794754423554,"kind":"thinking","text":"Noting it."}"#,
            #"{"id":"2db84f2f:toolu_015EWurddNboHwrfLZKfJmEh","ts_ms":1794754423554,"kind":"step","tool":"todo","intent":"Noting it","status":"ok"}"#,
            reply("63568b78:reply", 1_794_754_428_208, "I'll tell you."),
            end("63568b78:end", 1_794_754_431_057),
        ]
        // As herdr 0.9.5 sent it, and as a herdr that lists what it re-sent (`resent`). Without
        // the list the after page is not merged: the store reloads the newest page, which by
        // then holds the appended turn.
        let shapes: [[String]?] = [nil, ["abe83412", "f505eb3c", "23cbfb00", "bcf1ae30"]]
        for marks in shapes {
            var newestRequests = 0
            let (client, transport) = scripted { params in
                guard params["after"] == nil else {
                    return Self.page(resent + appended, after: "a2", session: "01a086e3", resent: marks)
                }
                newestRequests += 1
                return Self.page(newestRequests == 1 ? newest : newest + appended,
                                 before: "b1", after: newestRequests == 1 ? "a1" : "a3", session: "01a086e3")
            }
            let store = TranscriptStore(target: "w1:p9Y")
            await store.refresh(client: client)
            let outgoing = store.stageOutgoing(text: "When will it be ready?", author: .guest(name: nil))
            await store.refresh(client: client)
            // The poll says what it holds: the newest page, from its `before` cursor on.
            let poll = transport.requests.last { $0.params["after"] != nil }
            XCTAssertEqual(poll?.params["held_from"] as? String, "b1")
            XCTAssertEqual(newestRequests, marks == nil ? 2 : 1, "resent: \(String(describing: marks))")

            XCTAssertEqual(store.entries.map(\.id), [
                "a7902a04", "c2592b34:reply", "c2592b34:end", "bcf1ae30", "b46a7d09:reply", "b46a7d09:end",
                "b2f25ccb", "2db84f2f:thinking", "2db84f2f:toolu_015EWurddNboHwrfLZKfJmEh", "63568b78:reply",
                "63568b78:end",
            ], "resent: \(String(describing: marks))")
            XCTAssertEqual(store.turns.map(\.id), ["a7902a04", "bcf1ae30", "b2f25ccb"])
            XCTAssertEqual(store.turns.last?.items.map(\.id),
                           ["2db84f2f:thinking", "63568b78:reply"])
            // An old prompt with the same words is not the send just staged.
            XCTAssertTrue(store.outbox.messages.contains(where: { $0.id == outgoing }))
            // An older page still brings them, in place.
            XCTAssertTrue(store.hasOlder)
        }
    }

    private static func timed(_ id: String, _ ms: UInt64?, _ kind: String = "reply",
                              extra: String = #""text":"x","final":true"#) -> String {
        let ts = ms.map { #""ts_ms":\#($0),"# } ?? ""
        return #"{"id":"\#(id)",\#(ts)"kind":"\#(kind)",\#(extra)}"#
    }

    private static let guestPrompt = #""text":"old","author":"guest","origin":"other""#

    func testAfterPageKeepsNewEntriesOlderThanTheWindowWhenTheWholeSessionIsHeld() async throws {
        // #686: with the whole session held, nothing unknown is a replay. A reply behind the
        // window through clock skew, or without ts_ms (decoded as 0), is new and kept.
        let (client, _) = scripted { params in
            params["after"] == nil
                ? Self.page([Self.timed("u", 2000, "user", extra: #""text":"hi","author":"owner""#)], after: "a1")
                : Self.page([Self.timed("r1", 1999), Self.timed("r2", nil)], after: "a2")
        }
        let store = TranscriptStore(target: "w1:p9Y")
        await store.refresh(client: client)
        XCTAssertFalse(store.hasOlder)
        await store.refresh(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["u", "r1", "r2"])
    }

    func testAfterPageKeepsNewNonReplayEntriesOlderThanTheWindowWhileHistoryIsUnloaded() async throws {
        // #686: with older history unloaded, only origin-marked user prompts are replays;
        // a reply, turn end or owner prompt behind the window is new and kept.
        let (client, _) = scripted { params in
            params["after"] == nil
                ? Self.page([Self.timed("u", 2000, "user", extra: #""text":"hi","author":"owner""#)],
                            before: "b1", after: "a1")
                : Self.page([
                    Self.timed("r", 1999),
                    Self.timed("e", 1500, "turn_end", extra: #""status":"done""#),
                    Self.timed("p", 1000, "user", extra: #""text":"again","author":"owner""#),
                    Self.timed("n", nil),
                ], after: "a2")
        }
        let store = TranscriptStore(target: "w1:p9Y")
        await store.refresh(client: client)
        XCTAssertTrue(store.hasOlder)
        await store.refresh(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["u", "r", "e", "p", "n"])
    }

    func testAfterPageWithoutResentReloadsRatherThanDropAReplayGuess() async throws {
        // Guards the #684 chat wall against a herdr that does not list what it re-sent (no
        // `resent`): an unknown marked prompt older than the oldest held, with history
        // unloaded, is not appended after the newest turn. The page is not merged; the newest
        // page replaces it, and there a replay is history (not in it) and a newer one is kept.
        var newestRequests = 0
        let (client, transport) = scripted { params in
            guard params["after"] == nil else {
                return Self.page([
                    Self.timed("old", 1999, "user", extra: Self.guestPrompt),
                    Self.timed("new", 2001, "user", extra: Self.guestPrompt),
                ], after: "a2")
            }
            newestRequests += 1
            let owner = Self.timed("u", 2000, "user", extra: #""text":"hi","author":"owner""#)
            return newestRequests == 1
                ? Self.page([owner], before: "b1", after: "a1")
                : Self.page([owner, Self.timed("new", 2001, "user", extra: Self.guestPrompt)],
                            before: "b1", after: "a3")
        }
        let store = TranscriptStore(target: "w1:p9Y")
        await store.refresh(client: client)
        await store.refresh(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["u", "new"])
        XCTAssertTrue(store.hasOlder)
        await store.refresh(client: client)
        XCTAssertEqual(transport.requests.last { $0.params["after"] != nil }?.params["after"] as? String, "a3",
                       "the next poll goes on from the reloaded page")
    }

    func testAfterPageWithoutResentKeepsANewGuestPromptOlderThanTheWindow() async throws {
        // #736: a guest prompt appended after a clock rollback is older than the held owner
        // prompt. Without `resent` the page cannot tell it from a replay, so instead of
        // dropping it (and moving the cursor past it) the store reloads the newest page,
        // which holds it; with `resent: []` it is merged as new. Either way the prompt and its
        // reply are shown and the reply answers the guest's turn.
        for marks: [String]? in [nil, []] {
            var newestRequests = 0
            let (client, transport) = scripted { params in
                guard params["after"] == nil else {
                    return Self.page([
                        Self.timed("g", 1999, "user", extra: Self.guestPrompt),
                        Self.timed("r", 2001),
                    ], after: "a2", resent: marks)
                }
                newestRequests += 1
                let owner = Self.timed("u", 2000, "user", extra: #""text":"hi","author":"owner""#)
                return newestRequests == 1
                    ? Self.page([owner], before: "b1", after: "a1")
                    : Self.page([owner, Self.timed("g", 1999, "user", extra: Self.guestPrompt),
                                 Self.timed("r", 2001)], before: "b1", after: "a3")
            }
            let label = "resent: \(String(describing: marks))"
            let store = TranscriptStore(target: "w1:p9Y")
            await store.refresh(client: client)
            XCTAssertTrue(store.hasOlder)
            await store.refresh(client: client)
            XCTAssertEqual(store.entries.map(\.id), ["u", "g", "r"], label)
            XCTAssertEqual(store.turns.map(\.id), ["u", "g"], label)
            XCTAssertEqual(store.turns.last?.items.map(\.id), ["r"], label)
            XCTAssertTrue(store.hasOlder, label)
            XCTAssertEqual(newestRequests, marks == nil ? 2 : 1, label)
            await store.refresh(client: client)
            XCTAssertEqual(transport.requests.last?.params["after"] as? String, marks == nil ? "a3" : "a2", label)
        }
    }

    func testAfterPageWithResentListKeepsANewGuestPromptOlderThanTheWindow() async throws {
        // #706: a guest prompt appended after a clock rollback is older than the held owner
        // prompt. herdr does not list it as re-sent, so it is new: it and its reply (after
        // or also behind the window) are appended, and the reply answers the guest's turn.
        for replyMs: UInt64 in [2001, 1999] {
            let (client, _) = scripted { params in
                params["after"] == nil
                    ? Self.page([Self.timed("u", 2000, "user", extra: #""text":"hi","author":"owner""#)],
                                before: "b1", after: "a1")
                    : Self.page([
                        Self.timed("g", 1999, "user", extra: Self.guestPrompt),
                        Self.timed("r", replyMs),
                    ], after: "a2", resent: [])
            }
            let store = TranscriptStore(target: "w1:p9Y")
            await store.refresh(client: client)
            XCTAssertTrue(store.hasOlder)
            await store.refresh(client: client)
            XCTAssertEqual(store.entries.map(\.id), ["u", "g", "r"], "reply at \(replyMs)")
            XCTAssertEqual(store.turns.map(\.id), ["u", "g"], "reply at \(replyMs)")
            XCTAssertEqual(store.turns.last?.items.map(\.id), ["r"], "reply at \(replyMs)")
        }
    }

    func testAfterPageWithResentListDropsOnlyReplaysOfUnloadedHistory() async throws {
        // #706: what herdr lists in `resent` came from before the after cursor. One the store
        // does not hold is history an older page brings, whatever its timestamp; one it holds
        // takes its new mark in place. Everything unlisted is new, whatever its timestamp.
        let (client, _) = scripted { params in
            params["after"] == nil
                ? Self.page([Self.timed("h", 2000, "user", extra: #""text":"old","author":"guest""#)],
                            before: "b1", after: "a1")
                : Self.page([
                    Self.timed("old", 2500, "user", extra: Self.guestPrompt),
                    Self.timed("h", 2000, "user", extra: Self.guestPrompt),
                    Self.timed("new", 1000, "user", extra: Self.guestPrompt),
                ], after: "a2", resent: ["old", "h"])
        }
        let store = TranscriptStore(target: "w1:p9Y")
        await store.refresh(client: client)
        await store.refresh(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["h", "new"])
        guard case .user(_, _, .other)? = store.entries.first?.kind else {
            return XCTFail("the held prompt takes its re-sent mark")
        }
        XCTAssertTrue(store.hasOlder)
    }

    func testLocalAnswerHidesTheButtonsUntilTheServerReportsIt() async {
        let ask = Self.entry("a1", "ask", extra: #""questions":[{"question":"Merge?","options":["Yes","No"],"multi":false}]"#)
        let pending = #"{"id":"a1","questions":[{"question":"Merge?","options":["Yes","No"],"multi":false}],"answerable":true}"#
        let (client, _) = scripted { _ in Self.page([ask], pendingAsk: pending) }
        let store = TranscriptStore(target: "w1:p1")
        await store.refresh(client: client)
        guard case .ask(_, _, let before)? = store.turns.last?.items.last else { return XCTFail() }
        XCTAssertNotNil(before)

        store.noteAnswered(askID: "a1", option: "Yes")
        XCTAssertNil(store.pendingAsk)
        guard case .ask(_, let answered, let after)? = store.turns.last?.items.last else { return XCTFail() }
        XCTAssertNil(after)
        XCTAssertEqual(answered.answer, ["Yes"])

        // A refresh that still reports the question open keeps the answer sent from here.
        await store.refresh(client: client)
        guard case .ask(_, let kept, let again)? = store.turns.last?.items.last else { return XCTFail() }
        XCTAssertNil(again)
        XCTAssertEqual(kept.answer, ["Yes"])
    }

    /// omp's HTML-form ask (herdr `form_status`): a form that timed out or was cancelled is
    /// over even though herdr gives it no `answer`, so a `pending_ask` one refresh behind
    /// must not bring its controls back.
    func testEndedFormAskIsNotPendingWhenPendingAskLags() async {
        let compat = #""questions":[{"question":"Where to build","options":["Preview","Apex"],"multi":false,"recommended":0}]"#
        for status in ["timed_out", "cancelled"] {
            let ask = Self.entry("a1", "ask", extra: compat + #","form":{"intro":null,"fields":[]},"form_status":"\#(status)""#)
            let pending = #"{"id":"a1",\#(compat),"answerable":false,"form":{"intro":null,"fields":[]},"form_answerable":true}"#
            let (client, _) = scripted { _ in Self.page([ask], pendingAsk: pending) }
            let store = TranscriptStore(target: "w1:p1")
            await store.refresh(client: client)
            guard case .ask(_, _, let open)? = store.turns.last?.items.last else { return XCTFail("no ask") }
            XCTAssertNil(open, "a \(status) form offers nothing to answer")
        }
    }

    func testFailedRefreshKeepsTheConversationAndRecordsTheError() async {
        var calls = 0
        let (client, _) = scripted { _ in
            calls += 1
            return calls == 1 ? Self.page([Self.entry("r1")], after: "a1")
                : RecordingTransport.errorReply(code: "transcript_unavailable", message: "missing")
        }
        let store = TranscriptStore(target: "w1:p1")
        await store.refresh(client: client)
        await store.refresh(client: client)
        XCTAssertEqual(store.entries.map(\.id), ["r1"])
        XCTAssertEqual(store.lastError as? AgentTranscriptError, .unavailable)
    }

    /// Replays agent.transcript responses captured from a real isolated server
    /// (herdr 071556a9) with a real omp producer (5fa7a6f3) and model-generated
    /// recaps. Proves the app reads the live wire shape, not only hand-written JSON.
    func testCapturedLiveServerRecapShowsClearsAndReplacesPerTurn() async throws {
        func fixture(_ name: String) throws -> String {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures/live-recap-\(name).json")
            return try String(contentsOf: url, encoding: .utf8)
        }
        let replies = try ["transcript-turn1", "transcript-turn2-before-recap", "transcript-turn2"].map(fixture)
        var call = 0
        let (client, _) = scripted { _ in
            defer { call += 1 }
            return replies[min(call, replies.count - 1)]
        }
        let store = TranscriptStore(target: "w1:p1")

        await store.refresh(client: client)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.recap?.turnID, "0f44ffc7")
        XCTAssertEqual(store.recap?.text, "The typo fix in README.md has been completed successfully. "
            + "Next, verify the fix by reviewing the updated README.md for correctness.")

        await store.refresh(client: client)
        XCTAssertNil(store.lastError)
        XCTAssertNil(store.recap, "new work must clear the previous turn's recap")

        await store.refresh(client: client)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.recap?.turnID, "01c9d94d")
        XCTAssertTrue(store.recap?.text.hasPrefix("The task was to fix a typo in README.md and add") == true)
        let recapText = try XCTUnwrap(store.recap?.text)
        let entryTexts = store.entries.compactMap { entry -> String? in
            switch entry.kind {
            case let .user(text, _, _), let .reply(text, _), let .summary(text, _, _): text
            default: nil
            }
        }
        XCTAssertEqual(entryTexts.count, 4, "both real prompts and both real replies decode")
        XCTAssertFalse(entryTexts.contains(recapText), "the recap must not appear as a conversation entry")
    }

    func testChatRecoveryNeededTracksTemporaryTranscriptUnsupportedAndClearsOnRetry() async {
        XCTAssertTrue(AgentChatSupport.needsRecovery("agy", transcriptCapable: true, agyCapable: true, unsupported: true))
        XCTAssertFalse(AgentChatSupport.needsRecovery("agy", transcriptCapable: true, agyCapable: false, unsupported: true))
        XCTAssertFalse(AgentChatSupport.needsRecovery("agy", transcriptCapable: true, agyCapable: true, unsupported: false))
        XCTAssertTrue(AgentChatSupport.needsRecovery("omp", transcriptCapable: true, agyCapable: false, unsupported: true))
        XCTAssertFalse(AgentChatSupport.needsRecovery("claude", transcriptCapable: true, agyCapable: true, unsupported: true))
        XCTAssertEqual(AgentChatSupport.recoveryDelays.first, 1)

        var calls = 0
        let (client, _) = scripted { _ in
            calls += 1
            if calls == 1 {
                return RecordingTransport.errorReply(code: "transcript_unsupported",
                                                     message: "the agent has not opened a conversation database")
            }
            return Self.page([
                Self.entry("u1", "user", extra: #""text":"Hey""#),
                Self.entry("r1", extra: #""text":"Ready","final":true"#),
            ], after: "a1")
        }
        let store = TranscriptStore(target: "w1:p2")
        await store.refresh(client: client)
        let refused = (store.lastError as? AgentTranscriptError) == .unsupported
        XCTAssertTrue(refused)
        XCTAssertTrue(AgentChatSupport.needsRecovery("agy", transcriptCapable: true, agyCapable: true, unsupported: refused))

        // Recovery poll succeeds once the agy DB opens: unsupported clears and Chat recovers.
        await store.refresh(client: client)
        let stillRefused = (store.lastError as? AgentTranscriptError) == .unsupported
        XCTAssertFalse(stillRefused)
        XCTAssertFalse(AgentChatSupport.needsRecovery("agy", transcriptCapable: true, agyCapable: true, unsupported: stillRefused))
        XCTAssertEqual(store.entries.map(\.id), ["u1", "r1"])

        // Permanent guest refusal (`guest_forbidden`) does not classify as temporary
        // `AgentTranscriptError.unsupported`, so the pane recovery loop stops.
        let (forbiddenClient, _) = scripted { _ in
            RecordingTransport.errorReply(code: "guest_forbidden", message: "guests may not read transcripts")
        }
        let forbiddenStore = TranscriptStore(target: "w1:p3")
        await forbiddenStore.refresh(client: forbiddenClient)
        XCTAssertEqual((forbiddenStore.lastError as? APIError)?.code, "guest_forbidden")
        let recoverableAfterForbidden = (forbiddenStore.lastError as? AgentTranscriptError) == .unsupported
        XCTAssertFalse(recoverableAfterForbidden)
        XCTAssertFalse(AgentChatSupport.needsRecovery("agy", transcriptCapable: true, agyCapable: true,
                                                      unsupported: recoverableAfterForbidden))
    }

    func testChatRecoveryForClaudeAndCodexTracksUnsupportedFallbackAndGuestRefusal() async {
        // Capability on vs off for both labels.
        XCTAssertTrue(AgentChatSupport.needsRecovery("claude", transcriptCapable: true, agyCapable: false,
                                                     claudeCapable: true, codexCapable: false, unsupported: true))
        XCTAssertFalse(AgentChatSupport.needsRecovery("claude", transcriptCapable: true, agyCapable: false,
                                                      claudeCapable: false, codexCapable: true, unsupported: true))
        XCTAssertTrue(AgentChatSupport.needsRecovery("codex", transcriptCapable: true, agyCapable: false,
                                                     claudeCapable: false, codexCapable: true, unsupported: true))
        XCTAssertFalse(AgentChatSupport.needsRecovery("codex", transcriptCapable: true, agyCapable: false,
                                                      claudeCapable: true, codexCapable: false, unsupported: true))
        XCTAssertFalse(AgentChatSupport.needsRecovery("claude", transcriptCapable: true, agyCapable: false,
                                                      claudeCapable: true, codexCapable: true, unsupported: false))

        // transcript_unsupported puts the store in .unsupported (terminal fallback, no error card),
        // then clears once the session file becomes readable on a later poll.
        var calls = 0
        let (client, _) = scripted { _ in
            calls += 1
            if calls == 1 {
                return RecordingTransport.errorReply(code: "transcript_unsupported",
                                                     message: "the agent has not reported a session")
            }
            return Self.page([
                Self.entry("u1", "user", extra: #""text":"Check the build""#),
                Self.entry("r1", extra: #""text":"Build is green.","final":true"#),
            ], after: "a1")
        }
        let store = TranscriptStore(target: "w1:p4")
        await store.refresh(client: client)
        let refused = (store.lastError as? AgentTranscriptError) == .unsupported
        XCTAssertTrue(refused)
        XCTAssertTrue(AgentChatSupport.needsRecovery("claude", transcriptCapable: true, agyCapable: false,
                                                     claudeCapable: true, codexCapable: false, unsupported: refused))

        await store.refresh(client: client)
        let stillRefused = (store.lastError as? AgentTranscriptError) == .unsupported
        XCTAssertFalse(stillRefused)
        XCTAssertFalse(AgentChatSupport.needsRecovery("claude", transcriptCapable: true, agyCapable: false,
                                                      claudeCapable: true, codexCapable: false, unsupported: stillRefused))
        XCTAssertEqual(store.entries.map(\.id), ["u1", "r1"])

        // Guest: permanent guest_forbidden refusal stops recovery for codex/claude.
        let (guestForbiddenClient, _) = scripted { _ in
            RecordingTransport.errorReply(code: "guest_forbidden", message: "guests may not read transcripts")
        }
        let guestStore = TranscriptStore(target: "w1:p5")
        await guestStore.refresh(client: guestForbiddenClient)
        XCTAssertEqual((guestStore.lastError as? APIError)?.code, "guest_forbidden")
        let recoverableAfterGuestForbidden = (guestStore.lastError as? AgentTranscriptError) == .unsupported
        XCTAssertFalse(recoverableAfterGuestForbidden)
        XCTAssertFalse(AgentChatSupport.needsRecovery("codex", transcriptCapable: true, agyCapable: false,
                                                      claudeCapable: true, codexCapable: true,
                                                      unsupported: recoverableAfterGuestForbidden))
    }

    // MARK: - Compaction decoding and store state

    func testCompactingAndSummaryTokensDecodeWithAndWithoutNewFields() throws {
        func decodePage(_ json: String) throws -> AgentTranscriptPage {
            try JSONDecoder().decode(AgentTranscriptPage.self, from: Data(json.utf8))
        }
        let withFields = try decodePage(#"""
        {
          "agent": "herdr-app",
          "pane_id": "w1:p1",
          "session_id": "s1",
          "compacting": { "since_ms": 1700000001000, "reason": "auto", "manual": false },
          "entries": [
            { "id": "sum1", "ts_ms": 1700000005000, "kind": "summary",
              "text": "Earlier messages were summarised",
              "tokens_before": 163000, "tokens_after": 35000 }
          ]
        }
        """#)
        XCTAssertEqual(withFields.compacting, TranscriptCompacting(sinceMs: 1_700_000_001_000, reason: "auto", manual: false))
        XCTAssertEqual(withFields.entries.count, 1)
        XCTAssertEqual(withFields.entries[0].kind,
                       .summary(text: "Earlier messages were summarised", tokensBefore: 163_000, tokensAfter: 35_000))

        let legacy = try decodePage(#"""
        {
          "agent": "herdr-app",
          "entries": [
            { "id": "sum0", "ts_ms": 1700000000000, "kind": "summary",
              "text": "Earlier messages were summarised" }
          ]
        }
        """#)
        XCTAssertNil(legacy.compacting)
        XCTAssertEqual(legacy.entries[0].kind,
                       .summary(text: "Earlier messages were summarised", tokensBefore: nil, tokensAfter: nil))

        let nullCompacting = try decodePage(#"""
        {
          "agent": "herdr-app",
          "compacting": null,
          "entries": []
        }
        """#)
        XCTAssertNil(nullCompacting.compacting)
    }

    func testTranscriptTokensFormattingAndSummaryLabel() {
        XCTAssertEqual(TranscriptTokens.format(512), "512")
        XCTAssertEqual(TranscriptTokens.format(1_000), "1k")
        XCTAssertEqual(TranscriptTokens.format(35_000), "35k")
        XCTAssertEqual(TranscriptTokens.format(163_000), "163k")
        XCTAssertEqual(TranscriptTokens.format(163_499), "163k")
        XCTAssertEqual(TranscriptTokens.format(163_500), "164k")
        XCTAssertEqual(TranscriptTokens.format(1_200_000), "1.2M")
        XCTAssertEqual(TranscriptTokens.summaryLabel(text: "Earlier messages were summarised",
                                                     tokensBefore: 163_000, tokensAfter: 35_000),
                       "Context compacted · 163k → 35k")
        XCTAssertEqual(TranscriptTokens.summaryLabel(text: "Earlier messages were summarised",
                                                     tokensBefore: nil, tokensAfter: nil),
                       "Earlier messages were summarised")
    }

    func testServerCapabilitiesTranscriptCompacting() throws {
        let on = try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{"transcript_compacting":true}"#.utf8))
        XCTAssertTrue(on.transcriptCompacting)
        let off = try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{"transcript_compacting":false}"#.utf8))
        XCTAssertFalse(off.transcriptCompacting)
        let legacy = try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{}"#.utf8))
        XCTAssertFalse(legacy.transcriptCompacting)
    }

    func testStoreTracksCompactingStartAndEndWithSummaryTokens() {
        let store = TranscriptStore(target: "w1:p1")
        var changes = 0
        store.onChange = { changes += 1 }

        let compacting = TranscriptCompacting(sinceMs: 1_700_000_001_000, reason: "auto", manual: false)
        store.applyNewest(AgentTranscriptPage(entries: [], after: "a0", compacting: compacting))
        XCTAssertTrue(store.isCompacting)
        XCTAssertEqual(store.compacting, compacting)
        XCTAssertEqual(changes, 1)

        // Identical live refresh does not re-notify.
        store.mergeAfter(AgentTranscriptPage(entries: [], after: "a0", compacting: compacting))
        XCTAssertEqual(changes, 1)

        // Compaction ends and appends a summary entry with token counts.
        let summary = TranscriptEntry(
            id: "sum1",
            tsMs: 1_700_000_005_000,
            kind: .summary(text: "Earlier messages were summarised", tokensBefore: 163_000, tokensAfter: 35_000)
        )
        store.mergeAfter(AgentTranscriptPage(entries: [summary], after: "a1", compacting: nil))
        XCTAssertFalse(store.isCompacting)
        XCTAssertNil(store.compacting)
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(store.turns.last?.items, [
            .summary(id: "sum1", text: "Earlier messages were summarised", tokensBefore: 163_000, tokensAfter: 35_000),
        ])
    }
}
