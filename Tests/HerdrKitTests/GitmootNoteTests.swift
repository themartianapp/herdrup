import Foundation
import XCTest
@testable import HerdrKit

final class GitmootNoteTests: XCTestCase {
    private static let pongWithGitmootShow =
        #"{"id":"x","result":{"type":"pong","version":"0.9.6","protocol":23,"capabilities":{"agent_transcript":true,"gitmoot_message_show":true}}}"#
    private static let pongWithoutGitmootShow =
        #"{"id":"x","result":{"type":"pong","version":"0.9.5","protocol":23,"capabilities":{"agent_transcript":true}}}"#

    func testTranscriptNoteDecodesHowItsJobsEnded() throws {
        for (field, expected) in [
            (#", "job_statuses": ["completed", "failed"]"#, ["completed", "failed"]),
            (#", "job_statuses": 7"#, []),
            ("", []),
        ] {
            let json = #"{"id":"n1","ts_ms":1,"kind":"note","source":"async_result","title":"t","body":"b"\#(field)}"#
            guard case .note(let note) = try JSONDecoder().decode(TranscriptEntry.self, from: Data(json.utf8)).kind else {
                return XCTFail("expected .note")
            }
            XCTAssertEqual(note.jobStatuses, expected)
        }
    }

    // MARK: - TranscriptNote message_ids decoding

    func testTranscriptNoteDecodesMessageIDsWhenPresentAndDefaultsEmptyWhenAbsent() throws {
        let withStringIDs = """
        {
          "id": "n1",
          "ts_ms": 1700000000000,
          "kind": "note",
          "source": "gitmoot",
          "title": "New inbox activity",
          "from": "fleetup",
          "body": "message 702409 [message] thread 701636 from fleetup; gitmoot message show 702409: ok",
          "message_ids": ["702409", "702411", "702424"]
        }
        """
        let entry1 = try JSONDecoder().decode(TranscriptEntry.self, from: Data(withStringIDs.utf8))
        guard case .note(let note1) = entry1.kind else {
            return XCTFail("expected .note")
        }
        XCTAssertEqual(note1.source, .gitmoot)
        XCTAssertEqual(note1.messageIDs, ["702409", "702411", "702424"])

        let withNumericIDs = """
        {
          "id": "n2",
          "ts_ms": 1700000000001,
          "kind": "note",
          "source": "gitmoot",
          "title": "New inbox activity",
          "body": "ok",
          "message_ids": [702409, 702411]
        }
        """
        let entry2 = try JSONDecoder().decode(TranscriptEntry.self, from: Data(withNumericIDs.utf8))
        guard case .note(let note2) = entry2.kind else {
            return XCTFail("expected .note")
        }
        XCTAssertEqual(note2.messageIDs, ["702409", "702411"])

        let withoutIDs = """
        {
          "id": "n3",
          "ts_ms": 1700000000002,
          "kind": "note",
          "source": "gitmoot",
          "title": "Review approved",
          "from": "reviewer",
          "body": "LGTM"
        }
        """
        let entry3 = try JSONDecoder().decode(TranscriptEntry.self, from: Data(withoutIDs.utf8))
        guard case .note(let note3) = entry3.kind else {
            return XCTFail("expected .note")
        }
        XCTAssertEqual(note3.messageIDs, [])
    }

    // MARK: - ServerCapabilities.gitmootMessageShow

    func testServerCapabilitiesDecodesGitmootMessageShowDefaultFalse() throws {
        let on = try JSONDecoder().decode(
            ServerCapabilities.self,
            from: Data(#"{"gitmoot_message_show":true}"#.utf8)
        )
        XCTAssertTrue(on.gitmootMessageShow)

        let off = try JSONDecoder().decode(
            ServerCapabilities.self,
            from: Data(#"{"gitmoot_message_show":false}"#.utf8)
        )
        XCTAssertFalse(off.gitmootMessageShow)

        let legacy = try JSONDecoder().decode(ServerCapabilities.self, from: Data("{}".utf8))
        XCTAssertFalse(legacy.gitmootMessageShow)
    }

    // MARK: - GitmootNoteParser

    func testParserHandlesRealMultiMessageGitmootBody() {
        let body = """
        gitmoot reply event for org-reply:herdr-app: New inbox activity; gitmoot message inbox. 3 messages: 702409, 702411, 702424. message 702409 [message] thread 701636 from fleetup; gitmoot message show 702409: FLEETUP: Both are rolled to ... message 702411 [message] thread 702411 from herdrup-ci; gitmoot message show 702411: herdrup-ci: profiled ...

        Message IDs: 702409, 702411, 702424. Read with `gitmoot message show 702409`, ...
        """
        let note = TranscriptNote(
            source: .gitmoot,
            title: "gitmoot reply event for org-reply:herdr-app",
            from: nil,
            body: body
        )

        let parsed = GitmootNoteParser.parse(note)
        XCTAssertEqual(parsed.to, "herdr-app")
        XCTAssertEqual(parsed.messageIDs, ["702409", "702411", "702424"])
        XCTAssertEqual(parsed.messageCount, 3)
        XCTAssertEqual(parsed.senders, ["fleetup", "herdrup-ci"])
        XCTAssertEqual(parsed.kind, "message")
        XCTAssertEqual(parsed.messages.count, 2)
        XCTAssertEqual(
            parsed.messages[0],
            GitmootNoteMessage(
                id: "702409",
                kind: "message",
                thread: "701636",
                from: "fleetup",
                excerpt: "FLEETUP: Both are rolled to ..."
            )
        )
        XCTAssertEqual(
            parsed.messages[1],
            GitmootNoteMessage(
                id: "702411",
                kind: "message",
                thread: "702411",
                from: "herdrup-ci",
                excerpt: "herdrup-ci: profiled ..."
            )
        )
        // Redundant sender prefix stripped for the card's single-line excerpt.
        XCTAssertEqual(parsed.cardExcerpt, "profiled ...")
        // Resolved sheet slots include the 3rd referenced ID too.
        XCTAssertEqual(parsed.resolvedMessages.map(\.id), ["702409", "702411", "702424"])
        XCTAssertEqual(parsed.resolvedMessages[2].excerpt, "")
    }

    func testParserHandlesRealSingleMessageGitmootBody() {
        let body = """
        gitmoot reply event for org-reply:herdr-app: New inbox activity; message 702438 [message] thread 702411 from herdrup-ci; gitmoot message show 702438: herdrup-ci: design draft at ...

        Message ID: 702438.
        """
        let note = TranscriptNote(
            source: .gitmoot,
            title: "New inbox activity",
            from: nil,
            body: body,
            messageIDs: ["702438"]
        )

        let parsed = GitmootNoteParser.parse(note)
        XCTAssertEqual(parsed.to, "herdr-app")
        XCTAssertEqual(parsed.messageIDs, ["702438"])
        XCTAssertEqual(parsed.messageCount, 1)
        XCTAssertEqual(parsed.senders, ["herdrup-ci"])
        XCTAssertEqual(parsed.kind, "message")
        XCTAssertEqual(parsed.messages.count, 1)
        XCTAssertEqual(parsed.messages[0].id, "702438")
        XCTAssertEqual(parsed.messages[0].thread, "702411")
        XCTAssertEqual(parsed.messages[0].from, "herdrup-ci")
        XCTAssertEqual(parsed.messages[0].excerpt, "herdrup-ci: design draft at ...")
        XCTAssertEqual(parsed.cardExcerpt, "design draft at ...")
    }

    func testParserIgnoresMessageCountPhrasesInsideExcerpts() {
        let body = "gitmoot reply event for org-reply:herdr-app: New inbox activity; message 702438 [message] thread 702411 from herdrup-ci; gitmoot message show 702438: herdrup-ci: retried 2 messages: 41, 97 and both passed"
        let withWireIDs = TranscriptNote(
            source: .gitmoot,
            title: "New inbox activity",
            from: nil,
            body: body,
            messageIDs: ["702438"]
        )
        let parsedWithWire = GitmootNoteParser.parse(withWireIDs)
        XCTAssertEqual(parsedWithWire.messageIDs, ["702438"])
        XCTAssertEqual(parsedWithWire.messageCount, 1)

        let withoutWireIDs = TranscriptNote(
            source: .gitmoot,
            title: "New inbox activity",
            from: nil,
            body: body
        )
        let parsedWithoutWire = GitmootNoteParser.parse(withoutWireIDs)
        XCTAssertEqual(parsedWithoutWire.messageIDs, ["702438"])
        XCTAssertEqual(parsedWithoutWire.messageCount, 1)
    }

    func testMessageCountMatchesResolvedSlotsWhenWireIDsAreAuthoritative() {
        // #1469: when wire message_ids is authoritative (1 id) and the body quotes another
        // message header, messageCount must equal resolvedMessages.count (1), and senders /
        // cardExcerpt must not include the unreferenced quoted message.
        let body = """
        gitmoot reply event for org-reply:herdr-app: New inbox activity; message 702438 [message] thread 702411 from herdrup-ci; gitmoot message show 702438: herdrup-ci: quoting message 702409 [message] thread 701636 from fleetup; gitmoot message show 702409: please look
        """
        let note = TranscriptNote(
            source: .gitmoot,
            title: "New inbox activity",
            from: nil,
            body: body,
            messageIDs: ["702438"]
        )

        let parsed = GitmootNoteParser.parse(note)
        XCTAssertEqual(parsed.messageIDs, ["702438"])
        XCTAssertEqual(parsed.resolvedMessages.count, 1)
        XCTAssertEqual(parsed.messageCount, parsed.resolvedMessages.count)
        XCTAssertEqual(parsed.senders, ["herdrup-ci"])
        XCTAssertNotEqual(parsed.cardExcerpt, "please look")
    }

    func testParserExtractsRecipientFromAwaitedFactFor() {
        let body = "awaited fact for herdr-app: message 702500 [review] thread 701000 from reviewer; gitmoot message show 702500: Approved."
        let note = TranscriptNote(source: .gitmoot, title: "Awaited fact", body: body)

        let parsed = GitmootNoteParser.parse(note)
        XCTAssertEqual(parsed.to, "herdr-app")
        XCTAssertEqual(parsed.kind, "review")
        XCTAssertEqual(parsed.senders, ["reviewer"])
        XCTAssertEqual(parsed.messageIDs, ["702500"])
        XCTAssertEqual(parsed.cardExcerpt, "Approved.")
    }

    func testParserFallsBackToTitleFromAndBodyWhenNothingParses() {
        let note = TranscriptNote(
            source: .gitmoot,
            title: "Review approved · herdr #305",
            from: "herdr-kimi-review",
            body: "Approved. The cursor follows its row and the pages meet without gaps."
        )

        let parsed = GitmootNoteParser.parse(note)
        XCTAssertNil(parsed.to)
        XCTAssertTrue(parsed.messages.isEmpty)
        XCTAssertTrue(parsed.messageIDs.isEmpty)
        XCTAssertEqual(parsed.messageCount, 0)
        XCTAssertEqual(parsed.senders, ["herdr-kimi-review"])
        XCTAssertNil(parsed.kind)
        XCTAssertEqual(parsed.senderLabel(fallbackTitle: note.title), "herdr-kimi-review")
        XCTAssertEqual(parsed.cardExcerpt, "Approved. The cursor follows its row and the pages meet without gaps.")
    }

    // MARK: - HerdrClient.gitmootMessageShow

    func testGitmootMessageShowEncodesParamsAndDecodesResponse() async throws {
        let transport = RecordingTransport { method, _ in
            if method == "ping" { return Self.pongWithGitmootShow }
            return Self.encodeResult([
                "type": "gitmoot_message",
                "id": 702409,
                "thread_id": 701636,
                "reply_to": 702393,
                "from": "fleetup",
                "to": "herdr-app",
                "message": "FLEETUP: Both are rolled to 0.9.5.",
                "created_at": "2026-12-20 14:33:11",
                "kind": "message",
            ])
        }
        let client = HerdrClient(transport: transport)
        let supported = await client.advertisesGitmootMessageShow()
        XCTAssertTrue(supported)

        let msg = try await client.gitmootMessageShow(id: "702409")
        XCTAssertEqual(msg.id, "702409")
        XCTAssertEqual(msg.threadID, "701636")
        XCTAssertEqual(msg.replyTo, "702393")
        XCTAssertEqual(msg.from, "fleetup")
        XCTAssertEqual(msg.to, "herdr-app")
        XCTAssertEqual(msg.message, "FLEETUP: Both are rolled to 0.9.5.")
        XCTAssertEqual(msg.createdAt, "2026-12-20 14:33:11")
        XCTAssertEqual(msg.kind, "message")

        let last = try transport.last()
        XCTAssertEqual(last.method, "gitmoot.message.show")
        XCTAssertEqual(last.params["id"] as? String, "702409")
    }

    func testGitmootMessageShowDecodesStringIDsAndNilOptionalFields() async throws {
        let transport = RecordingTransport { method, _ in
            if method == "ping" { return Self.pongWithGitmootShow }
            return Self.encodeResult([
                "type": "gitmoot_message",
                "id": "702411",
                "from": "herdrup-ci",
                "to": "herdr-app",
                "message": "Profiled iphone-app.",
                "created_at": "2026-12-20 14:35:00",
                "kind": "message",
            ])
        }
        let client = HerdrClient(transport: transport)
        let msg = try await client.gitmootMessageShow(id: "702411")
        XCTAssertEqual(msg.id, "702411")
        XCTAssertNil(msg.threadID)
        XCTAssertNil(msg.replyTo)
    }

    func testGitmootMessageShowThrowsUnsupportedWhenCapabilityAbsent() async {
        let transport = RecordingTransport { method, _ in
            if method == "ping" { return Self.pongWithoutGitmootShow }
            XCTFail("must not call \(method) when capability is absent")
            return #"{"id":"x","error":{"code":"invalid_request","message":"unexpected"}}"#
        }
        let client = HerdrClient(transport: transport)
        let supported = await client.advertisesGitmootMessageShow()
        XCTAssertFalse(supported)

        do {
            _ = try await client.gitmootMessageShow(id: "702409")
            XCTFail("expected GitmootMessageError.unsupported")
        } catch let error as GitmootMessageError {
            XCTAssertEqual(error, .unsupported)
            XCTAssertFalse(error.plainReason.isEmpty)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testGitmootMessageShowMapsServerErrorCodes() async {
        let cases: [(code: String, message: String, expected: GitmootMessageError)] = [
            ("invalid_params", "id must be digits", .invalidParams("id must be digits")),
            ("gitmoot_missing", "gitmoot binary not found", .gitmootMissing("gitmoot binary not found")),
            ("gitmoot_message_not_found", "no such message 999", .notFound("no such message 999")),
            ("gitmoot_failed", "exit status 1", .failed("exit status 1")),
            ("invalid_request", "unknown variant `gitmoot.message.show`", .unsupported),
        ]

        for testCase in cases {
            let transport = RecordingTransport { method, _ in
                if method == "ping" { return Self.pongWithGitmootShow }
                return Self.encodeError(code: testCase.code, message: testCase.message)
            }
            let client = HerdrClient(transport: transport)
            do {
                _ = try await client.gitmootMessageShow(id: "702409")
                XCTFail("expected error for \(testCase.code)")
            } catch let error as GitmootMessageError {
                XCTAssertEqual(error, testCase.expected)
                XCTAssertFalse(error.plainReason.isEmpty)
            } catch {
                XCTFail("unexpected error for \(testCase.code): \(error)")
            }
        }
    }

    // MARK: - GitmootMessage.parseCreatedAt

    func testParseCreatedAtHandlesRFC3339AndSQLiteUTC() throws {
        // 2026-12-20T14:33:11Z
        let expected = Date(timeIntervalSince1970: 1_797_777_191)

        let rfcUTC = try XCTUnwrap(GitmootMessage.parseCreatedAt("2026-12-20T14:33:11Z"))
        XCTAssertEqual(rfcUTC.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.001)

        let rfcFrac = try XCTUnwrap(GitmootMessage.parseCreatedAt("2026-12-20T14:33:11.500Z"))
        XCTAssertEqual(rfcFrac.timeIntervalSince1970, expected.timeIntervalSince1970 + 0.5, accuracy: 0.001)

        let rfcOffset = try XCTUnwrap(GitmootMessage.parseCreatedAt("2026-12-20T15:33:11+01:00"))
        XCTAssertEqual(rfcOffset.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.001)

        let sqlite = try XCTUnwrap(GitmootMessage.parseCreatedAt("2026-12-20 14:33:11"))
        XCTAssertEqual(sqlite.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.001)

        XCTAssertNil(GitmootMessage.parseCreatedAt(""))
        XCTAssertNil(GitmootMessage.parseCreatedAt("   "))
        XCTAssertNil(GitmootMessage.parseCreatedAt("not-a-timestamp"))
    }

    // MARK: - Helpers

    private static func encodeResult(_ result: [String: Any]) -> String {
        let payload: [String: Any] = ["id": "x", "result": result]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        return String(decoding: data, as: UTF8.self)
    }

    private static func encodeError(code: String, message: String) -> String {
        let payload: [String: Any] = ["id": "x", "error": ["code": code, "message": message]]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        return String(decoding: data, as: UTF8.self)
    }
}
