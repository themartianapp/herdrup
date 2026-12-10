import Foundation
import XCTest
@testable import HerdrKit

final class GramReplyTests: XCTestCase {

    // MARK: - ServerCapabilities.gramReply

    func testServerCapabilitiesGramReplyDecoding() throws {
        let on = try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{"gram_reply":true}"#.utf8))
        XCTAssertTrue(on.gramReply)

        let off = try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{"gram_reply":false}"#.utf8))
        XCTAssertFalse(off.gramReply)

        let omitted = try JSONDecoder().decode(ServerCapabilities.self, from: Data("{}".utf8))
        XCTAssertFalse(omitted.gramReply, "older daemons omit gram_reply and must default false")
    }

    // MARK: - GramMessage decoding (legacy & reply/notification wire fields)

    func testGramMessageDecodesWithoutReplyFieldsOnOlderDaemons() throws {
        let json = """
        {
          "id": "gram-legacy-1",
          "direction": "agent_to_owner",
          "from": "scout",
          "text": "build finished",
          "created_unix_ms": 1750000000000,
          "read_by_owner": false
        }
        """
        let message = try JSONDecoder().decode(GramMessage.self, from: Data(json.utf8))
        XCTAssertEqual(message.id, "gram-legacy-1")
        XCTAssertNil(message.replyTo)
        XCTAssertNil(message.replyPreview)
        XCTAssertNil(message.notification)
        XCTAssertNil(message.replyTarget)
    }

    func testGramMessageDecodesFullReplyAndNotificationFields() throws {
        let json = """
        {
          "id": "gram-reply-1",
          "direction": "owner_to_agent",
          "from": "owner",
          "to": "hetzner/scout",
          "text": "Ship it",
          "created_unix_ms": 1750000005000,
          "read_by_owner": true,
          "reply_to": "gram-parent-1",
          "reply_preview": {
            "id": "gram-parent-1",
            "from": "hetzner/scout",
            "text_excerpt": "PR #808 is green and ready",
            "has_file": true
          },
          "notification": {
            "status": "delivered_inbox",
            "target": "hetzner/scout",
            "via": "gitmoot",
            "detail": "msg-42",
            "updated_unix_ms": 1750000006200
          },
          "reply_target": "hetzner/scout"
        }
        """
        let message = try JSONDecoder().decode(GramMessage.self, from: Data(json.utf8))
        XCTAssertEqual(message.replyTo, "gram-parent-1")
        XCTAssertEqual(
            message.replyPreview,
            GramReplyPreview(
                id: "gram-parent-1",
                from: "hetzner/scout",
                textExcerpt: "PR #808 is green and ready",
                hasFile: true
            )
        )
        XCTAssertEqual(message.replyPreview?.senderDisplayName, "scout")
        XCTAssertEqual(
            message.notification,
            GramNotificationStatus(
                status: .deliveredInbox,
                target: "hetzner/scout",
                via: "gitmoot",
                detail: "msg-42",
                updatedUnixMs: 1750000006200
            )
        )
        XCTAssertEqual(message.replyTarget, "hetzner/scout")
    }

    func testGramNotificationStateDecodesAllKnownAndUnknownStates() throws {
        let cases: [(wire: String, expected: GramNotificationState)] = [
            ("pending", .pending),
            ("delivered_inbox", .deliveredInbox),
            ("delivered_prompt", .deliveredPrompt),
            ("agent_blocked", .agentBlocked),
            ("agent_offline", .agentOffline),
            ("no_target", .noTarget),
            ("failed", .failed),
            ("delivered_webhook_v2", .unknown("delivered_webhook_v2")),
        ]
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        for (wire, expected) in cases {
            let json = """
            {
              "id": "g-\(wire)",
              "direction": "owner_to_agent",
              "from": "owner",
              "text": "ok",
              "created_unix_ms": 1750000000000,
              "read_by_owner": true,
              "notification": {
                "status": "\(wire)",
                "target": "scout",
                "updated_unix_ms": 1750000001000
              }
            }
            """
            let message = try decoder.decode(GramMessage.self, from: Data(json.utf8))
            XCTAssertEqual(message.notification?.status, expected, "wire state \(wire)")

            // Round-trip encode/decode on GramNotificationStatus
            let encoded = try encoder.encode(message.notification)
            let roundTripped = try decoder.decode(GramNotificationStatus.self, from: encoded)
            XCTAssertEqual(roundTripped, message.notification)
            XCTAssertEqual(roundTripped.status.rawValue, wire)
        }
    }

    func testGramReplyPreviewDefaultsHasFileFalseWhenOmitted() throws {
        let json = #"{"id":"g1","from":"owner","text_excerpt":"hello"}"#
        let preview = try JSONDecoder().decode(GramReplyPreview.self, from: Data(json.utf8))
        XCTAssertFalse(preview.hasFile)
        XCTAssertEqual(preview.senderDisplayName, "You")
        XCTAssertEqual(preview.displayExcerpt, "hello")
    }

    func testGramReplyPreviewAttachmentOnlyExcerptAndFallbackResolution() {
        let file = GramFile(name: "report.pdf", size: 1024, mime: "application/pdf", sha256: "abc")
        let parent = GramMessage(
            id: "g-parent", direction: .agentToOwner, from: "hetzner/scout",
            text: "", createdUnixMs: 1750000000000, readByOwner: true, file: file
        )
        let synthesized = GramReplyPreview.from(message: parent)
        XCTAssertEqual(synthesized.id, "g-parent")
        XCTAssertEqual(synthesized.senderDisplayName, "scout")
        XCTAssertTrue(synthesized.hasFile)
        XCTAssertEqual(synthesized.displayExcerpt, "report.pdf")

        let fileOnlyEmpty = GramReplyPreview(id: "g-parent", from: "scout", textExcerpt: "", hasFile: true)
        XCTAssertEqual(fileOnlyEmpty.displayExcerpt, "Attachment")

        let replyWithoutServerPreview = GramMessage(
            id: "g-reply", direction: .ownerToAgent, from: "owner", text: "thanks",
            createdUnixMs: 1750000001000, readByOwner: true, replyTo: "g-parent"
        )
        XCTAssertEqual(replyWithoutServerPreview.resolvedReplyPreview(in: [parent]), synthesized)
        XCTAssertNil(replyWithoutServerPreview.resolvedReplyPreview(in: []))

        let serverPreview = GramReplyPreview(id: "g-parent", from: "scout", textExcerpt: "server snapshot", hasFile: false)
        let replyWithServerPreview = GramMessage(
            id: "g-reply-2", direction: .ownerToAgent, from: "owner", text: "thanks",
            createdUnixMs: 1750000001000, readByOwner: true, replyTo: "g-parent",
            replyPreview: serverPreview
        )
        XCTAssertEqual(replyWithServerPreview.resolvedReplyPreview(in: [parent]), serverPreview)
    }

    // MARK: - Notification status display copy

    func testNotificationStatusDisplayText() {
        let cases: [(GramNotificationState, String?, String)] = [
            (.pending, "hetzner/scout", "Notifying scout…"),
            (.pending, nil, "Notifying…"),
            (.deliveredInbox, "scout", "Notified scout via inbox"),
            (.deliveredPrompt, "w1:p2/jarvis", "Notified jarvis in terminal"),
            (.agentBlocked, "scout", "Saved · scout blocked on dialog"),
            (.agentOffline, "scout", "Saved · scout offline"),
            (.noTarget, nil, "Saved · not from a live agent"),
            (.failed, "scout", "Saved · notification failed"),
            (.unknown("future_state"), "scout", "Saved"),
        ]
        for (state, target, expected) in cases {
            let status = GramNotificationStatus(status: state, target: target, updatedUnixMs: 1)
            XCTAssertEqual(status.displayText, expected, "displayText mismatch for \(state)")
        }
    }

    // MARK: - GramPostParams encoding & HerdrClient.gramPost

    func testGramPostParamsOmitsReplyToWhenNilAndEncodesWhenPresent() throws {
        let withoutReply = HerdrClient.GramPostParams(text: "hello", to: nil, file: nil, replyTo: nil)
        let withoutData = try JSONEncoder().encode(withoutReply)
        let withoutJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: withoutData) as? [String: Any]
        )
        XCTAssertEqual(withoutJSON["text"] as? String, "hello")
        XCTAssertNil(withoutJSON["reply_to"], "reply_to must be omitted when nil for older daemons")

        let withReply = HerdrClient.GramPostParams(text: "looks good", to: "scout", file: nil, replyTo: "gram-42")
        let withData = try JSONEncoder().encode(withReply)
        let withJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: withData) as? [String: Any]
        )
        XCTAssertEqual(withJSON["text"] as? String, "looks good")
        XCTAssertEqual(withJSON["to"] as? String, "scout")
        XCTAssertEqual(withJSON["reply_to"] as? String, "gram-42")
    }

    func testHerdrClientGramPostWireRequestWithAndWithoutReplyTo() async throws {
        let replyJSON = """
        {"id":"1","result":{"type":"gram_sent","message":{"id":"gram-posted","direction":"owner_to_agent","from":"owner","to":"scout","text":"hi","created_unix_ms":1750000000000,"read_by_owner":true,"reply_to":"gram-orig","notification":{"status":"pending","target":"scout","updated_unix_ms":1750000000000}}}}
        """
        let transport = RecordingTransport(reply: replyJSON)
        let client = HerdrClient(transport: transport)

        _ = try await client.gramPost(text: "plain", to: nil)
        let first = try transport.last()
        XCTAssertEqual(first.method, "gram.post")
        XCTAssertNil(first.params["reply_to"])

        let posted = try await client.gramPost(text: "hi", to: nil, replyTo: "gram-orig")
        let second = try transport.last()
        XCTAssertEqual(second.method, "gram.post")
        XCTAssertEqual(second.params["reply_to"] as? String, "gram-orig")
        XCTAssertEqual(posted.replyTo, "gram-orig")
        XCTAssertEqual(posted.notification?.status, .pending)
    }

    // MARK: - GramInbox pending notification tracking & transitions

    func testGramInboxTracksPendingNotificationsAndDetectsSettlement() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let recentMs = UInt64(now.timeIntervalSince1970 * 1000) - 5_000
        let staleMs = UInt64(now.timeIntervalSince1970 * 1000) - 120_000

        let pendingMsg = GramMessage(
            id: "g-1", direction: .ownerToAgent, from: "owner", to: "scout",
            text: "go ahead", createdUnixMs: recentMs, readByOwner: true,
            replyTo: "g-0",
            replyPreview: GramReplyPreview(id: "g-0", from: "scout", textExcerpt: "ready?"),
            notification: GramNotificationStatus(status: .pending, target: "scout", updatedUnixMs: recentMs)
        )
        let settledMsg = GramMessage(
            id: "g-1", direction: .ownerToAgent, from: "owner", to: "scout",
            text: "go ahead", createdUnixMs: recentMs, readByOwner: true,
            replyTo: "g-0",
            replyPreview: GramReplyPreview(id: "g-0", from: "scout", textExcerpt: "ready?"),
            notification: GramNotificationStatus(status: .deliveredInbox, target: "scout", via: "gitmoot", updatedUnixMs: recentMs + 1200)
        )

        var inbox = GramInbox()
        XCTAssertTrue(inbox.apply(GramListAnswer(messages: [pendingMsg], digest: "d1", storeID: "s1")))
        XCTAssertTrue(inbox.hasPendingNotification(now: now))
        XCTAssertEqual(inbox.messages.first?.replyPreview?.id, "g-0")
        XCTAssertEqual(inbox.messages.first?.notification?.status, .pending)

        // Transitioning notification from .pending -> .deliveredInbox on the same message id counts as changed.
        XCTAssertTrue(inbox.apply(GramListAnswer(messages: [settledMsg], digest: "d2", storeID: "s1")))
        XCTAssertFalse(inbox.hasPendingNotification(now: now))
        XCTAssertEqual(inbox.messages.first?.notification?.status, .deliveredInbox)

        // A stale pending message older than the fast-poll window must not keep fast polling forever.
        let stalePending = GramMessage(
            id: "g-old", direction: .ownerToAgent, from: "owner", to: "scout",
            text: "old", createdUnixMs: staleMs, readByOwner: true,
            notification: GramNotificationStatus(status: .pending, target: "scout", updatedUnixMs: staleMs)
        )
        inbox.apply(GramListAnswer(messages: [stalePending], digest: "d3", storeID: "s1"))
        XCTAssertFalse(inbox.hasPendingNotification(now: now))
    }
}
