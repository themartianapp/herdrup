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
        let serverPreview = GramReplyPreview(id: "g-parent", from: "scout", textExcerpt: "server snapshot", hasFile: false)
        let replyWithServerPreview = GramMessage(
            id: "g-reply-2", direction: .ownerToAgent, from: "owner", text: "thanks",
            createdUnixMs: 1750000001000, readByOwner: true, replyTo: "g-parent",
            replyPreview: serverPreview
        )

        let byID = [parent.id: parent]
        XCTAssertEqual(replyWithoutServerPreview.resolvedReplyPreview(in: byID), synthesized)
        XCTAssertNil(replyWithoutServerPreview.resolvedReplyPreview(in: [:]))
        XCTAssertEqual(replyWithServerPreview.resolvedReplyPreview(in: byID), serverPreview)
    }

    // MARK: - Notification status displayParts

    func testNotificationStatusDisplayParts() {
        let cases: [(GramNotificationState, String?, String, String)] = [
            (.pending, "hetzner/scout", "Notifying", "scout…"),
            (.pending, nil, "Notifying…", ""),
            (.deliveredInbox, "scout", "Notified", "scout via inbox"),
            (.deliveredInbox, nil, "Notified", "via inbox"),
            (.deliveredPrompt, "w1:p2/jarvis", "Notified", "jarvis in terminal"),
            (.deliveredPrompt, nil, "Notified", "in terminal"),
            (.agentBlocked, "scout", "Saved", "· scout blocked on dialog"),
            (.agentBlocked, nil, "Saved", "· blocked on dialog"),
            (.agentOffline, "scout", "Saved", "· scout offline"),
            (.agentOffline, nil, "Saved", "· offline"),
            (.noTarget, nil, "Saved", "· not from a live agent"),
            (.failed, "scout", "Saved", "· notification failed"),
            (.unknown("future_state"), "scout", "Saved", ""),
        ]
        for (state, target, expectedLead, expectedRest) in cases {
            let status = GramNotificationStatus(status: state, target: target, updatedUnixMs: 1)
            let parts = status.displayParts
            XCTAssertEqual(parts.lead, expectedLead, "lead mismatch for \(state)")
            XCTAssertEqual(parts.rest, expectedRest, "rest mismatch for \(state)")
        }
    }

    // MARK: - Reply banner title & placeholder target

    func testReplyBannerTitleAndPlaceholderTarget() {
        let ownDirect = GramMessage(
            id: "g-own", direction: .ownerToAgent, from: "owner", to: "hetzner/alpha",
            text: "status?", createdUnixMs: 1, readByOwner: true, replyTarget: "hetzner/alpha"
        )
        XCTAssertEqual(ownDirect.replyBannerTitle(), "Replying to your message → alpha")
        XCTAssertEqual(ownDirect.replyBannerTitle(explicitRecipient: "hetzner/builder"), "Replying to your message → @builder")
        XCTAssertEqual(ownDirect.replyPlaceholderTarget, "alpha")

        let ownQueue = GramMessage(
            id: "g-own-q", direction: .ownerToAgent, from: "owner",
            text: "anybody?", createdUnixMs: 2, readByOwner: true
        )
        XCTAssertEqual(ownQueue.replyBannerTitle(), "Replying to your message")
        XCTAssertEqual(ownQueue.replyBannerTitle(explicitRecipient: "builder"), "Replying to your message → @builder")
        XCTAssertEqual(ownQueue.replyPlaceholderTarget, "your message")

        let agentMsg = GramMessage(
            id: "g-agent", direction: .agentToOwner, from: "hetzner/scout",
            text: "ready", createdUnixMs: 3, readByOwner: true, replyTarget: "hetzner/scout"
        )
        XCTAssertEqual(agentMsg.replyBannerTitle(), "Replying to scout")
        XCTAssertEqual(agentMsg.replyBannerTitle(explicitRecipient: "hetzner/scout"), "Replying to scout")
        XCTAssertEqual(agentMsg.replyBannerTitle(explicitRecipient: "hetzner/builder"), "Replying to scout → @builder")
        XCTAssertEqual(agentMsg.replyPlaceholderTarget, "scout")

        let renamedAgent = GramMessage(
            id: "g-renamed", direction: .agentToOwner, from: "old-scout",
            text: "moved", createdUnixMs: 4, readByOwner: true, replyTarget: "hetzner/new-scout"
        )
        XCTAssertEqual(renamedAgent.replyBannerTitle(), "Replying to old-scout → new-scout")
        XCTAssertEqual(renamedAgent.replyBannerTitle(explicitRecipient: "builder"), "Replying to old-scout → @builder")
        XCTAssertEqual(renamedAgent.replyPlaceholderTarget, "new-scout")

        let offlineOrScript = GramMessage(
            id: "g-script", direction: .agentToOwner, from: "cron-bot",
            text: "nightly", createdUnixMs: 5, readByOwner: true, replyTarget: nil
        )
        XCTAssertEqual(offlineOrScript.replyBannerTitle(), "Replying to cron-bot")
        XCTAssertEqual(offlineOrScript.replyPlaceholderTarget, "cron-bot")
    }

    func testReplyBannerTitleDistinguishesQualifiedSameNameOverrideAndNeutralOwnCopy() {
        let londonScout = GramMessage(
            id: "g-london", direction: .agentToOwner, from: "london/scout",
            text: "status ok", createdUnixMs: 10, readByOwner: true, replyTarget: "london/scout"
        )
        XCTAssertEqual(
            londonScout.replyBannerTitle(explicitRecipient: "paris/scout"),
            "Replying to london/scout → @paris/scout",
            "overriding london/scout to paris/scout must show the qualified destination"
        )
        XCTAssertEqual(
            londonScout.replyBannerTitle(explicitRecipient: "london/scout"),
            "Replying to scout",
            "explicitly addressing the same qualified sender collapses to bare name"
        )

        let movedSameName = GramMessage(
            id: "g-moved", direction: .agentToOwner, from: "london/scout",
            text: "status ok", createdUnixMs: 11, readByOwner: true, replyTarget: "paris/scout"
        )
        XCTAssertEqual(
            movedSameName.replyBannerTitle(),
            "Replying to london/scout → paris/scout"
        )

        let ownDirectSameName = GramMessage(
            id: "g-own-london", direction: .ownerToAgent, from: "owner", to: "london/scout",
            text: "check", createdUnixMs: 12, readByOwner: true, replyTarget: "london/scout"
        )
        XCTAssertEqual(
            ownDirectSameName.replyBannerTitle(explicitRecipient: "paris/scout"),
            "Replying to your message → @paris/scout"
        )

        let ownQueue = GramMessage(
            id: "g-own-queue", direction: .ownerToAgent, from: "owner",
            text: "open task", createdUnixMs: 13, readByOwner: true, replyTarget: nil
        )
        XCTAssertEqual(ownQueue.replyBannerTitle(), "Replying to your message")
        XCTAssertEqual(ownQueue.replyPlaceholderTarget, "your message")
    }

    // MARK: - GramPostParams encoding & HerdrClient.gramPost

    func testGramPostParamsOmitsReplyToAndNotifyWhenNilAndEncodesWhenPresent() throws {
        let plain = HerdrClient.GramPostParams(text: "hello", to: nil, file: nil, replyTo: nil, notify: nil)
        let plainData = try JSONEncoder().encode(plain)
        let plainJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: plainData) as? [String: Any]
        )
        XCTAssertEqual(plainJSON["text"] as? String, "hello")
        XCTAssertNil(plainJSON["reply_to"], "reply_to must be omitted when nil for older daemons")
        XCTAssertNil(plainJSON["notify"], "notify must be omitted when nil for older daemons")

        let withReplyAndSuppressNotify = HerdrClient.GramPostParams(
            text: "", to: "builder", file: nil, replyTo: "gram-42", notify: false
        )
        let data = try JSONEncoder().encode(withReplyAndSuppressNotify)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(json["text"] as? String, "")
        XCTAssertEqual(json["to"] as? String, "builder")
        XCTAssertEqual(json["reply_to"] as? String, "gram-42")
        XCTAssertEqual(json["notify"] as? Bool, false)
    }

    func testHerdrClientGramPostWireRequestWithAndWithoutReplyToAndNotify() async throws {
        let replyJSON = """
        {"id":"1","result":{"type":"gram_sent","message":{"id":"gram-posted","direction":"owner_to_agent","from":"owner","to":"scout","text":"hi","created_unix_ms":1750000000000,"read_by_owner":true,"reply_to":"gram-orig","notification":{"status":"pending","target":"scout","updated_unix_ms":1750000000000}}}}
        """
        let transport = RecordingTransport(reply: replyJSON)
        let client = HerdrClient(transport: transport)

        _ = try await client.gramPost(text: "plain", to: nil)
        let first = try transport.last()
        XCTAssertEqual(first.method, "gram.post")
        XCTAssertNil(first.params["reply_to"])
        XCTAssertNil(first.params["notify"])

        let posted = try await client.gramPost(text: "hi", to: "builder", replyTo: "gram-orig")
        let second = try transport.last()
        XCTAssertEqual(second.method, "gram.post")
        XCTAssertEqual(second.params["to"] as? String, "builder")
        XCTAssertEqual(second.params["reply_to"] as? String, "gram-orig")
        XCTAssertNil(second.params["notify"])
        XCTAssertEqual(posted.replyTo, "gram-orig")
        XCTAssertEqual(posted.notification?.status, .pending)

        _ = try await client.gramPost(text: "", to: "builder", replyTo: "gram-orig", notify: false)
        let third = try transport.last()
        XCTAssertEqual(third.method, "gram.post")
        XCTAssertEqual(third.params["to"] as? String, "builder")
        XCTAssertEqual(third.params["reply_to"] as? String, "gram-orig")
        XCTAssertEqual(third.params["notify"] as? Bool, false)
    }

    // MARK: - PendingAttachmentRoute & GramAttachmentRouteState

    func testPendingAttachmentRouteNeverResurrectsCancelledReplyTo() {
        let existing = PendingAttachmentRoute(to: "hetzner/builder", replyTo: "gram-scout-1")

        // When current replyTo is nil (owner cancelled the reply), resolve MUST NOT resurrect
        // the old replyTo or leak the reply's preserved recipient onto an unaddressed post.
        let afterCancel = PendingAttachmentRoute.resolve(
            existing: existing, explicitDraftTo: nil, replyTo: nil
        )
        XCTAssertNil(afterCancel.replyTo, "current replyTo == nil must stay nil")
        XCTAssertNil(afterCancel.to, "cancelled reply must not leak its preserved recipient")

        // Switching to a different reply parent also must not inherit the old reply's recipient.
        let switchedParent = PendingAttachmentRoute.resolve(
            existing: existing, explicitDraftTo: nil, replyTo: "gram-other-2"
        )
        XCTAssertEqual(switchedParent.replyTo, "gram-other-2")
        XCTAssertNil(switchedParent.to)

        // Same reply parent preserves the explicit recipient when draft was cleared.
        let sameParentRetry = PendingAttachmentRoute.resolve(
            existing: existing, explicitDraftTo: nil, replyTo: "gram-scout-1"
        )
        XCTAssertEqual(sameParentRetry.replyTo, "gram-scout-1")
        XCTAssertEqual(sameParentRetry.to, "hetzner/builder")

        // Typing a new explicit @recipient overrides the preserved recipient.
        let overrideRetry = PendingAttachmentRoute.resolve(
            existing: existing, explicitDraftTo: "hetzner/other", replyTo: "gram-scout-1"
        )
        XCTAssertEqual(overrideRetry.replyTo, "gram-scout-1")
        XCTAssertEqual(overrideRetry.to, "hetzner/other")
    }

    func testAttachmentRouteStateCancelWhileInFlightNeverResurrectsOnFailureOrRetry() {
        var state = GramAttachmentRouteState()

        // 1. Reply to scout's Gram, address @builder, send 2 files.
        let batch1 = state.beginSend(explicitDraftTo: "hetzner/builder", replyTo: "gram-scout-1")
        XCTAssertEqual(batch1.route, PendingAttachmentRoute(to: "hetzner/builder", replyTo: "gram-scout-1"))

        // 2. File 1 posts and clears draft. While file 2 is in flight, owner taps Cancel reply.
        state.invalidate()
        XCTAssertNil(state.pending)
        XCTAssertGreaterThan(state.generation, batch1.generation)

        // 3. File 2 fails transiently: stale batch must NOT be written back!
        state.finishSend(
            batch: batch1,
            succeeded: false,
            hasRemainingAttachments: true,
            clearedDraft: true
        )
        XCTAssertNil(state.pending, "failed in-flight batch must not resurrect cancelled route")
        XCTAssertNil(state.preservedRecipient(forReplyTo: nil))
        XCTAssertNil(state.preservedRecipient(forReplyTo: "gram-scout-1"))

        // 4. Owner taps Send again with empty draft and no active reply: goes to shared queue.
        let retryAfterCancel = state.beginSend(explicitDraftTo: nil, replyTo: nil)
        XCTAssertNil(retryAfterCancel.route.replyTo)
        XCTAssertNil(retryAfterCancel.route.to)
    }

    func testAttachmentRouteStatePreservesRecipientAcrossRetriesWithoutCancel() {
        var state = GramAttachmentRouteState()

        // Normal partial failure after caption file clears draft preserves @builder on same reply.
        let batch1 = state.beginSend(explicitDraftTo: "hetzner/builder", replyTo: "gram-scout-1")
        state.finishSend(
            batch: batch1,
            succeeded: false,
            hasRemainingAttachments: true,
            clearedDraft: true
        )
        XCTAssertEqual(state.pending, PendingAttachmentRoute(to: "hetzner/builder", replyTo: "gram-scout-1"))
        XCTAssertEqual(state.preservedRecipient(forReplyTo: "gram-scout-1"), "hetzner/builder")
        XCTAssertNil(state.preservedRecipient(forReplyTo: nil))

        // Retry 1 fails again (draft already empty, clearedDraft == false): still preserved.
        let batch2 = state.beginSend(explicitDraftTo: nil, replyTo: "gram-scout-1")
        XCTAssertEqual(batch2.route, PendingAttachmentRoute(to: "hetzner/builder", replyTo: "gram-scout-1"))
        state.finishSend(
            batch: batch2,
            succeeded: false,
            hasRemainingAttachments: true,
            clearedDraft: false
        )
        XCTAssertEqual(state.pending, PendingAttachmentRoute(to: "hetzner/builder", replyTo: "gram-scout-1"))

        // Retry 2 succeeds: clears pending cleanly.
        let batch3 = state.beginSend(explicitDraftTo: nil, replyTo: "gram-scout-1")
        state.finishSend(
            batch: batch3,
            succeeded: true,
            hasRemainingAttachments: false,
            clearedDraft: false
        )
        XCTAssertNil(state.pending)

        // Out-of-order partial failure where file 2 posted and captioned file 1 failed
        // (draft still contains @builder, clearedDraft == false) does NOT store phantom route.
        let batch4 = state.beginSend(explicitDraftTo: "hetzner/builder", replyTo: "gram-scout-1")
        state.finishSend(
            batch: batch4,
            succeeded: false,
            hasRemainingAttachments: true,
            clearedDraft: false
        )
        XCTAssertNil(state.pending)

        // Non-reply direct batch preserves @builder after draft clear, and explicit clear drops it.
        let directBatch = state.beginSend(explicitDraftTo: "hetzner/builder", replyTo: nil)
        state.finishSend(
            batch: directBatch,
            succeeded: false,
            hasRemainingAttachments: true,
            clearedDraft: true
        )
        XCTAssertEqual(state.preservedRecipient(forReplyTo: nil), "hetzner/builder")
        state.invalidate()
        XCTAssertNil(state.preservedRecipient(forReplyTo: nil))
    }

    @MainActor
    func testMultiAttachmentOutOfOrderSendNeverSuppressesNotifyAndDeliversCaption() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GramReplyNotifyTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        func stage(_ name: String, uploadID: String? = nil) throws -> ComposerAttachment {
            let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(name)
            try Data("bytes of \(name)".utf8).write(to: url)
            return ComposerAttachment(
                name: name, mime: "text/plain", isImage: false,
                staged: StagedAttachment(url: url, dir: dir, size: 16),
                uploadID: uploadID
            )
        }

        // File 1 (`report.txt`) carries the caption and is still uploading (uploadID == nil).
        // File 2 (`trace.txt`) already finished pre-uploading, so GramAttachmentSender posts it first.
        var staged = try [
            stage("report.txt", uploadID: nil),
            stage("trace.txt", uploadID: "pre-trace"),
        ]
        var postCounter = 0
        let transport = RecordingTransport { _, params in
            postCounter += 1
            let text = params["text"] as? String ?? ""
            return """
            {"id":"\(postCounter)","result":{"type":"gram_sent","message":{"id":"gram-posted-\(postCounter)","direction":"owner_to_agent","from":"owner","to":"hetzner/builder","text":"\(text)","created_unix_ms":1750000000000,"read_by_owner":true,"reply_to":"gram-scout-1"}}}
            """
        }
        let client = HerdrClient(transport: transport)
        var routeState = GramAttachmentRouteState()
        let batch = routeState.beginSend(explicitDraftTo: "hetzner/builder", replyTo: "gram-scout-1")
        let captionID = staged.first?.id

        let sender = GramAttachmentSender(
            upload: { _ in "up-report" },
            preUploaded: { file in file.name == "report.txt" ? "pre-report" : nil },
            post: { file, attachment in
                let isCaption = file.id == captionID
                let posted = try await client.gramPost(
                    text: isCaption ? "Compare both files" : "",
                    to: batch.route.to,
                    attachment: attachment,
                    replyTo: batch.route.replyTo
                )
                return posted.id
            },
            retryDelayNanoseconds: 0
        )

        let delivered = try await sender.send(staged) { updated in
            if let idx = staged.firstIndex(where: { $0.id == updated.id }) {
                staged[idx] = updated
            }
        }.get()

        XCTAssertEqual(delivered.map(\.name), ["report.txt", "trace.txt"])
        let requests = transport.requests
        XCTAssertEqual(requests.count, 2)

        // trace.txt posted first (empty caption) with default notification (notify omitted / nil).
        XCTAssertEqual(requests[0].method, "gram.post")
        XCTAssertEqual(requests[0].params["text"] as? String, "")
        XCTAssertEqual(requests[0].params["to"] as? String, "hetzner/builder")
        XCTAssertEqual(requests[0].params["reply_to"] as? String, "gram-scout-1")
        XCTAssertNil(requests[0].params["notify"], "first posted file must use default notification")

        // report.txt posted second WITH caption AND default notification (NEVER notify: false!).
        XCTAssertEqual(requests[1].method, "gram.post")
        XCTAssertEqual(requests[1].params["text"] as? String, "Compare both files")
        XCTAssertEqual(requests[1].params["to"] as? String, "hetzner/builder")
        XCTAssertEqual(requests[1].params["reply_to"] as? String, "gram-scout-1")
        XCTAssertNil(
            requests[1].params["notify"],
            "later captioned file must NEVER pass notify: false or the caption is dropped from the agent prompt"
        )
    }

    // MARK: - GramReplyJumpState (unified search-clear + jump intent + one-shot consumption)

    func testReplyJumpClearsSearchWithoutResettingWindowOrScrollingToNewest() {
        var state = GramReplyJumpState()
        let allIDs = (0..<140).map { "g-\($0)" }
        // Search matched only g-5 (a reply whose parent is g-115, hidden by search and past renderWindow 80).
        let visibleIDs = ["g-5"]

        let plan = state.planJump(
            to: "g-115",
            visibleMessageIDs: visibleIDs,
            allMessageIDs: allIDs,
            currentRenderLimit: 80,
            activeSearch: "reply-text"
        )
        XCTAssertEqual(plan, GramReplyJumpState.Plan(targetID: "g-115", renderLimit: 116, clearsSearch: true))
        XCTAssertEqual(state.pendingTargetID, "g-115")
        XCTAssertEqual(state.jumpToken, 1)

        // Search-clear handlers triggered by clearing `search = ""` must NOT reset renderLimit
        // or scroll back to the newest row!
        XCTAssertFalse(state.shouldResetRenderLimitOnSearchChange(newSearch: ""))
        XCTAssertFalse(state.shouldScrollToNewestOnSearchChange(newSearch: ""))

        // Subsequent normal search edits or clears behave normally again.
        XCTAssertTrue(state.shouldResetRenderLimitOnSearchChange(newSearch: "next"))
        XCTAssertTrue(state.shouldScrollToNewestOnSearchChange(newSearch: "next"))
        XCTAssertTrue(state.shouldResetRenderLimitOnSearchChange(newSearch: ""))
        XCTAssertTrue(state.shouldScrollToNewestOnSearchChange(newSearch: ""))

        // Scroll task consumes pendingTargetID once; remounting (e.g. returning from Saved) does not replay.
        XCTAssertEqual(state.consumePendingTarget(), "g-115")
        XCTAssertNil(state.consumePendingTarget())
    }

    func testReplyJumpVisibleParentAndClearPendingOnLeave() {
        var state = GramReplyJumpState()
        let allIDs = (0..<120).map { "g-\($0)" }

        // Parent is already visible inside the current search: must NOT clear search or suppress future clears.
        let visiblePlan = state.planJump(
            to: "g-90",
            visibleMessageIDs: allIDs,
            allMessageIDs: allIDs,
            currentRenderLimit: 80,
            activeSearch: "match"
        )
        XCTAssertEqual(visiblePlan, GramReplyJumpState.Plan(targetID: "g-90", renderLimit: 91, clearsSearch: false))
        XCTAssertTrue(state.shouldResetRenderLimitOnSearchChange(newSearch: ""))
        XCTAssertTrue(state.shouldScrollToNewestOnSearchChange(newSearch: ""))

        // Switching to Saved / leaving Inbox clears unconsumed pending target and suppression flags.
        state.clearPending()
        XCTAssertNil(state.pendingTargetID)
        XCTAssertNil(state.consumePendingTarget())

        // Missing target returns nil so caller knows to fetch older pages.
        let missing = state.planJump(
            to: "g-999",
            visibleMessageIDs: allIDs,
            allMessageIDs: allIDs,
            currentRenderLimit: 80,
            activeSearch: ""
        )
        XCTAssertNil(missing)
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

    // MARK: - Unified GramDraftAddress classification & GramAttachmentRouteState redesign

    func testCoalescedCaptionEditAndPostSuccessClearPreservesRetryDestination() {
        let builder = GramRecipient(from: "hetzner/builder", name: "builder", machine: "hetzner")
        let scout = GramRecipient(from: "hetzner/scout", name: "scout", machine: "hetzner")
        let agents = [builder, scout]

        // 1. Wording edit coalesced with post-success draft = "" BEFORE finishSend.
        var wordingBefore = GramAttachmentRouteState()
        let batch1 = wordingBefore.beginSend(explicitDraftTo: builder.from, replyTo: nil)
        wordingBefore.observeDraftDestination(GramDraftAddress.classify("", agents: agents).route)
        XCTAssertEqual(wordingBefore.generation, batch1.generation)
        wordingBefore.finishSend(batch: batch1, succeeded: false, hasRemainingAttachments: true, clearedDraft: true)
        XCTAssertEqual(wordingBefore.preservedRecipient(forReplyTo: nil), builder.from)
        XCTAssertEqual(wordingBefore.beginSend(explicitDraftTo: nil, replyTo: nil).route.to, builder.from)

        // 2. Wording edit coalesced with post-success draft = "" AFTER finishSend.
        var wordingAfter = GramAttachmentRouteState()
        let batch2 = wordingAfter.beginSend(explicitDraftTo: builder.from, replyTo: "gram-scout-1")
        wordingAfter.finishSend(batch: batch2, succeeded: false, hasRemainingAttachments: true, clearedDraft: true)
        wordingAfter.observeDraftDestination(GramDraftAddress.classify("", agents: agents).route)
        XCTAssertEqual(wordingAfter.preservedRecipient(forReplyTo: "gram-scout-1"), builder.from)
        XCTAssertEqual(
            wordingAfter.beginSend(explicitDraftTo: nil, replyTo: "gram-scout-1").route.to,
            builder.from
        )

        // 3. Mention-placement edit ("Please @builder ...") followed by / coalesced with
        // post-success draft = "" BOTH before and after finishSend.
        var placementBefore = GramAttachmentRouteState()
        let batch3 = placementBefore.beginSend(explicitDraftTo: builder.from, replyTo: nil)
        let movedMention = GramDraftAddress.classify("Please @builder Compare both files", agents: agents)
        XCTAssertEqual(movedMention.route, .agent(builder))
        placementBefore.observeDraftDestination(movedMention.route)
        XCTAssertEqual(placementBefore.generation, batch3.generation)
        placementBefore.observeDraftDestination(GramDraftAddress.classify("", agents: agents).route)
        placementBefore.finishSend(batch: batch3, succeeded: false, hasRemainingAttachments: true, clearedDraft: true)
        XCTAssertEqual(placementBefore.preservedRecipient(forReplyTo: nil), builder.from)

        var placementAfter = GramAttachmentRouteState()
        let batch4 = placementAfter.beginSend(explicitDraftTo: builder.from, replyTo: nil)
        placementAfter.finishSend(batch: batch4, succeeded: false, hasRemainingAttachments: true, clearedDraft: true)
        placementAfter.observeDraftDestination(GramDraftAddress.classify("", agents: agents).route)
        XCTAssertEqual(placementAfter.preservedRecipient(forReplyTo: nil), builder.from)

        // 4. Plain retry text with no @mention preserves the retry destination.
        let plainRetry = GramDraftAddress.classify("Trying file 2 again", agents: agents)
        XCTAssertEqual(plainRetry.route, .queue)
        placementAfter.observeDraftDestination(plainRetry.route)
        XCTAssertEqual(placementAfter.preservedRecipient(forReplyTo: nil), builder.from)
        XCTAssertEqual(placementAfter.beginSend(explicitDraftTo: nil, replyTo: nil).route.to, builder.from)
    }

    func testDraftClassificationAndRouteInvalidationStayConsistent() {
        let builder = GramRecipient(from: "hetzner/builder", name: "builder", machine: "hetzner")
        let ops = GramRecipient(from: "hetzner/ops", name: "ops", machine: "hetzner")
        let londonScout = GramRecipient(from: "london/scout", name: "scout", machine: "london")
        let parisScout = GramRecipient(from: "paris/scout", name: "scout", machine: "paris")
        let agents = [builder, ops, londonScout, parisScout]

        // 1. Unknown leading @mention followed by a known @mention classifies as .unknown for
        // BOTH Send and draft-edit route invalidation (never silently resolves @builder).
        let typoAddress = GramDraftAddress.classify("@typo Please ask @builder", agents: agents)
        XCTAssertEqual(typoAddress.route, .unknown("typo"))

        var state = GramAttachmentRouteState()
        let batch1 = state.beginSend(explicitDraftTo: builder.from, replyTo: nil)
        state.finishSend(batch: batch1, succeeded: false, hasRemainingAttachments: true, clearedDraft: true)
        XCTAssertEqual(state.preservedRecipient(forReplyTo: nil), builder.from)

        state.observeDraftDestination(typoAddress.route)
        XCTAssertNil(
            state.preservedRecipient(forReplyTo: nil),
            "@typo Please ask @builder must clear preserved route just as it blocks Send"
        )

        // 2. Ambiguous @scout (two agents share name, none picked) clears preserved route.
        let ambiguousAddress = GramDraftAddress.classify("@scout check logs", agents: agents)
        XCTAssertEqual(ambiguousAddress.route, .ambiguous("scout"))

        let batch2 = state.beginSend(explicitDraftTo: londonScout.from, replyTo: nil)
        state.finishSend(batch: batch2, succeeded: false, hasRemainingAttachments: true, clearedDraft: true)
        XCTAssertEqual(state.preservedRecipient(forReplyTo: nil), londonScout.from)

        // With pickedAgent matching london/scout, a non-leading @scout keeps london/scout.
        let pickedSame = GramDraftAddress.classify(
            "Please @scout check logs", agents: agents, pickedAgent: londonScout
        )
        XCTAssertEqual(pickedSame.route, .agent(londonScout))
        state.observeDraftDestination(pickedSame.route)
        XCTAssertEqual(state.preservedRecipient(forReplyTo: nil), londonScout.from)

        // Without a pick, @scout is ambiguous and clears the preserved route.
        state.observeDraftDestination(ambiguousAddress.route)
        XCTAssertNil(state.preservedRecipient(forReplyTo: nil))

        // 3. Explicit override (@ops) clears preserved route, and deleting back to "" keeps nil.
        let batch3 = state.beginSend(explicitDraftTo: builder.from, replyTo: nil)
        state.finishSend(batch: batch3, succeeded: false, hasRemainingAttachments: true, clearedDraft: true)
        XCTAssertEqual(state.preservedRecipient(forReplyTo: nil), builder.from)

        let overrideOps = GramDraftAddress.classify("@ops take over", agents: agents)
        XCTAssertEqual(overrideOps.route, .agent(ops))
        state.observeDraftDestination(overrideOps.route)
        XCTAssertNil(state.preservedRecipient(forReplyTo: nil))

        state.observeDraftDestination(GramDraftAddress.classify("", agents: agents).route)
        XCTAssertNil(
            state.preservedRecipient(forReplyTo: nil),
            "deleting @ops back to empty must stay nil (shared queue)"
        )
        XCTAssertNil(state.beginSend(explicitDraftTo: nil, replyTo: nil).route.to)

        // 4. Switching destination while a batch is in flight invalidates the batch so
        // finishSend cannot write stale hetzner/builder back.
        var inFlight = GramAttachmentRouteState()
        let batch4 = inFlight.beginSend(explicitDraftTo: builder.from, replyTo: nil)
        inFlight.observeDraftDestination(overrideOps.route)
        XCTAssertNotEqual(inFlight.generation, batch4.generation)
        inFlight.finishSend(batch: batch4, succeeded: false, hasRemainingAttachments: true, clearedDraft: true)
        XCTAssertNil(inFlight.preservedRecipient(forReplyTo: nil))
    }

    func testReplyBannerDistinguishesMovedSenderReverseOverride() {
        let moved = GramMessage(
            id: "g-moved", direction: .agentToOwner, from: "london/scout",
            text: "status", createdUnixMs: 1_750_000_000_000, readByOwner: true,
            replyTarget: "paris/scout"
        )
        // Explicitly overriding back to london/scout (when server default replyTarget is paris/scout)
        // must qualify the destination instead of collapsing to "Replying to scout".
        XCTAssertEqual(
            moved.replyBannerTitle(explicitRecipient: "london/scout"),
            "Replying to london/scout → @london/scout"
        )
        // Explicitly addressing paris/scout on a moved sender still qualifies both author and target.
        XCTAssertEqual(
            moved.replyBannerTitle(explicitRecipient: "paris/scout"),
            "Replying to london/scout → @paris/scout"
        )
        // Matching both from and replyTarget stays bare.
        let unmoved = GramMessage(
            id: "g-same", direction: .agentToOwner, from: "london/scout",
            text: "status", createdUnixMs: 1_750_000_000_000, readByOwner: true,
            replyTarget: "london/scout"
        )
        XCTAssertEqual(unmoved.replyBannerTitle(explicitRecipient: "london/scout"), "Replying to scout")

        // Renamed agent overridden to a different machine carrying the same bare name as replyTarget.
        let renamed = GramMessage(
            id: "g-renamed-same-bare", direction: .agentToOwner, from: "old-scout",
            text: "status", createdUnixMs: 1_750_000_000_000, readByOwner: true,
            replyTarget: "hetzner/new-scout"
        )
        XCTAssertEqual(
            renamed.replyBannerTitle(explicitRecipient: "paris/new-scout"),
            "Replying to old-scout → @paris/new-scout"
        )
        XCTAssertEqual(
            renamed.replyBannerTitle(explicitRecipient: "hetzner/new-scout"),
            "Replying to old-scout → @new-scout"
        )

        // Own direct message explicitly addressing the same agent keeps @bare.
        let ownDirect = GramMessage(
            id: "g-own-same", direction: .ownerToAgent, from: "owner", to: "hetzner/alpha",
            text: "status?", createdUnixMs: 1_750_000_000_000, readByOwner: true,
            replyTarget: "hetzner/alpha"
        )
        XCTAssertEqual(
            ownDirect.replyBannerTitle(explicitRecipient: "hetzner/alpha"),
            "Replying to your message → @alpha"
        )
    }
}
