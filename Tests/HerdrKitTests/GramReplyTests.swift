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
        let batch1 = state.beginSend(explicitDraftTo: "hetzner/builder", replyTo: "gram-scout-1", text: "@builder hi")
        XCTAssertEqual(batch1.route, PendingAttachmentRoute(to: "hetzner/builder", replyTo: "gram-scout-1"))

        // 2. File 1 posts and clears draft. While file 2 is in flight, owner taps Cancel reply.
        XCTAssertTrue(state.consumeDraftForSend(batch: batch1, currentDraft: "@builder hi"))
        state.observeDraftDestination(.queue, text: "")
        state.invalidateReply()
        XCTAssertNil(state.pending)
        XCTAssertGreaterThan(state.generation, batch1.generation)

        // 3. File 2 fails transiently: stale batch must NOT be written back!
        state.finishSend(
            batch: batch1,
            succeeded: false,
            hasRemainingAttachments: true,
            clearedDraft: true,
            text: ""
        )
        XCTAssertNil(state.pending, "failed in-flight batch must not resurrect cancelled route")
        XCTAssertNil(state.preservedRecipient(forReplyTo: nil))
        XCTAssertNil(state.preservedRecipient(forReplyTo: "gram-scout-1"))

        // 4. Owner taps Send again with empty draft and no active reply: goes to shared queue.
        let retryAfterCancel = state.beginSend(explicitDraftTo: nil, replyTo: nil, text: "")
        XCTAssertNil(retryAfterCancel.route.replyTo)
        XCTAssertNil(retryAfterCancel.route.to)
    }

    func testAttachmentRouteStatePreservesRecipientAcrossRetriesWithoutCancel() {
        var state = GramAttachmentRouteState()

        // Normal partial failure after caption file clears draft preserves @builder on same reply.
        let batch1 = state.beginSend(explicitDraftTo: "hetzner/builder", replyTo: "gram-scout-1", text: "@builder hi")
        XCTAssertTrue(state.consumeDraftForSend(batch: batch1, currentDraft: "@builder hi"))
        state.observeDraftDestination(.queue, text: "")
        state.finishSend(
            batch: batch1,
            succeeded: false,
            hasRemainingAttachments: true,
            clearedDraft: true,
            text: ""
        )
        XCTAssertEqual(state.pending, PendingAttachmentRoute(to: "hetzner/builder", replyTo: "gram-scout-1"))
        XCTAssertEqual(state.preservedRecipient(forReplyTo: "gram-scout-1"), "hetzner/builder")
        XCTAssertNil(state.preservedRecipient(forReplyTo: nil))

        // Retry 1 fails again (draft already empty, clearedDraft == false): still preserved.
        let batch2 = state.beginSend(explicitDraftTo: nil, replyTo: "gram-scout-1", text: "")
        XCTAssertEqual(batch2.route, PendingAttachmentRoute(to: "hetzner/builder", replyTo: "gram-scout-1"))
        state.finishSend(
            batch: batch2,
            succeeded: false,
            hasRemainingAttachments: true,
            clearedDraft: false,
            text: ""
        )
        XCTAssertEqual(state.pending, PendingAttachmentRoute(to: "hetzner/builder", replyTo: "gram-scout-1"))

        // Retry 2 succeeds: clears pending cleanly.
        let batch3 = state.beginSend(explicitDraftTo: nil, replyTo: "gram-scout-1", text: "")
        state.finishSend(
            batch: batch3,
            succeeded: true,
            hasRemainingAttachments: false,
            clearedDraft: false,
            text: ""
        )
        XCTAssertNil(state.pending)

        // Out-of-order partial failure where file 2 posted and captioned file 1 failed
        // (draft still contains @builder, clearedDraft == false) does NOT store phantom route.
        let batch4 = state.beginSend(explicitDraftTo: "hetzner/builder", replyTo: "gram-scout-1", text: "@builder hi")
        state.finishSend(
            batch: batch4,
            succeeded: false,
            hasRemainingAttachments: true,
            clearedDraft: false,
            text: "@builder hi"
        )
        XCTAssertNil(state.pending)

        // Non-reply direct batch preserves @builder after draft clear, and explicit clear drops it.
        let directBatch = state.beginSend(explicitDraftTo: "hetzner/builder", replyTo: nil, text: "@builder hi")
        XCTAssertTrue(state.consumeDraftForSend(batch: directBatch, currentDraft: "@builder hi"))
        state.observeDraftDestination(.queue, text: "")
        state.finishSend(
            batch: directBatch,
            succeeded: false,
            hasRemainingAttachments: true,
            clearedDraft: true,
            text: ""
        )
        XCTAssertEqual(state.preservedRecipient(forReplyTo: nil), "hetzner/builder")
        state.clearPreservedRecipient()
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
        let batch = routeState.beginSend(
            explicitDraftTo: "hetzner/builder",
            replyTo: "gram-scout-1",
            text: "@builder Compare both files"
        )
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

    /// A feed of `total` messages (g-0 newest) held by the daemon, its newest 40 loaded, and
    /// a tap on a quote as the Gram page runs it.
    @MainActor
    private final class QuoteTap {
        static let pageSize = 40
        let ids: [String]
        var inbox = GramInbox()
        var jump = GramReplyJumpState()
        var pagesLoaded = 0
        var pageResult: GramReplyJumpState.PageResult = .grew
        var concurrentPage = false

        init(total: Int, deleted: String? = nil) {
            ids = (0..<total).map { "g-\($0)" }.filter { $0 != deleted }
            inbox.apply(page(after: nil))
        }

        func page(after cursor: String?) -> GramListAnswer {
            let start = cursor.flatMap { ids.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            let end = min(start + Self.pageSize, ids.count)
            return GramListAnswer(
                messages: ids[start..<end].map {
                    GramMessage(id: $0, direction: .agentToOwner, from: "scout", text: $0,
                                createdUnixMs: 1_750_000_000_000, readByOwner: true)
                },
                digest: "d", storeID: "store-1", hasMore: end < ids.count, unreadCount: 0)
        }

        func tap(_ id: String) async -> GramReplyJumpState.SearchResult? {
            await GramReplyJumpState.find(
                maxPages: 5,
                plan: {
                    let loaded = inbox.messages.map(\.id)
                    return jump.planJump(to: id, visibleMessageIDs: loaded, allMessageIDs: loaded,
                                         currentRenderLimit: 80, activeSearch: "")
                },
                hasOlder: { inbox.nextCursor != nil },
                loadOlder: {
                    guard let cursor = inbox.nextCursor else { return .unchanged }
                    if pageResult == .grew || concurrentPage {
                        pagesLoaded += 1
                        _ = inbox.appendPage(page(after: cursor), generation: inbox.generation)
                    }
                    return pageResult
                }
            )
        }
    }

    /// #1195: a quote whose original is gone answers the tap instead of doing nothing.
    @MainActor
    func testTappingAQuoteOfADeletedMessageSaysItIsGone() async {
        let loaded = QuoteTap(total: 20, deleted: "g-7")
        let gone = await loaded.tap("g-7")
        XCTAssertEqual(gone, .missed(.unavailable))
        XCTAssertEqual(loaded.pagesLoaded, 0)

        let paged = QuoteTap(total: 100, deleted: "g-70")
        let goneAfterPaging = await paged.tap("g-70")
        XCTAssertEqual(goneAfterPaging, .missed(.unavailable))
        XCTAssertEqual(paged.pagesLoaded, 2, "only once every page is loaded")
    }

    /// #1195: an original further back than one tap looks says so, and the next tap goes on.
    @MainActor
    func testTappingAQuoteFurtherBackThanFivePagesOffersToGoOn() async {
        let feed = QuoteTap(total: 400)
        let first = await feed.tap("g-247")
        XCTAssertEqual(first, .missed(.notFoundYet))
        XCTAssertEqual(feed.pagesLoaded, 5)
        let second = await feed.tap("g-247")
        XCTAssertEqual(second, .found(.init(targetID: "g-247", renderLimit: 248, clearsSearch: false)))
        XCTAssertEqual(feed.pagesLoaded, 6)
    }

    @MainActor
    func testTappingAQuoteReportsAPageThatDidNotLoad() async {
        let feed = QuoteTap(total: 400)
        feed.pageResult = .failed
        let result = await feed.tap("g-60")
        XCTAssertEqual(result, .missed(.failed))
    }

    @MainActor
    func testBusyPageOffersAnotherQuoteTapInsteadOfReportingFailure() async {
        let feed = QuoteTap(total: 400)
        feed.pageResult = .unchanged
        let first = await feed.tap("g-60")
        XCTAssertEqual(first, .missed(.notFoundYet))
        feed.pageResult = .grew
        let second = await feed.tap("g-60")
        XCTAssertEqual(second, .found(.init(targetID: "g-60", renderLimit: 80, clearsSearch: false)))
    }

    @MainActor
    func testQuoteArrivingInAnotherFetchWinsOverAStaleOrFailedPage() async {
        for outcome in [GramReplyJumpState.PageResult.unchanged, .failed] {
            let feed = QuoteTap(total: 400)
            feed.concurrentPage = true
            feed.pageResult = outcome
            let result = await feed.tap("g-60")
            XCTAssertEqual(result, .found(.init(targetID: "g-60", renderLimit: 80, clearsSearch: false)))
        }
    }

    /// Leaving the page or tapping another quote cancels the look: no late note.
    @MainActor
    func testACancelledQuoteTapSaysNothing() async {
        let feed = QuoteTap(total: 400)
        let task = Task { @MainActor in await feed.tap("g-999") }
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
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

    // MARK: - Unified GramDraftAddress classification & GramAttachmentRouteState fail-safe snapshot

    func testCoalescedCaptionEditAndPostSuccessClearPreservesRetryDestination() {
        let builder = GramRecipient(from: "hetzner/builder", name: "builder", machine: "hetzner")
        let scout = GramRecipient(from: "hetzner/scout", name: "scout", machine: "hetzner")
        let agents = [builder, scout]
        let initialDraft = "@builder Compare both files"

        // 1. Programmatic caption clear delivered to `.onChange` BEFORE `finishSend` preserves retry route.
        var clearBeforeFinish = GramAttachmentRouteState()
        let batch1 = clearBeforeFinish.beginSend(
            explicitDraftTo: builder.from, replyTo: nil, text: initialDraft
        )
        XCTAssertTrue(clearBeforeFinish.consumeDraftForSend(batch: batch1, currentDraft: initialDraft))
        clearBeforeFinish.observeDraftDestination(GramDraftAddress.classify("", agents: agents).route, text: "")
        XCTAssertEqual(clearBeforeFinish.generation, batch1.generation)
        XCTAssertFalse(
            clearBeforeFinish.finishSend(
                batch: batch1, succeeded: false, hasRemainingAttachments: true,
                clearedDraft: true, text: ""
            )
        )
        XCTAssertEqual(clearBeforeFinish.preservedRecipient(forReplyTo: nil), builder.from)
        XCTAssertEqual(clearBeforeFinish.beginSend(explicitDraftTo: nil, replyTo: nil, text: "").route.to, builder.from)

        // 2. Programmatic caption clear delivered to `.onChange` AFTER `finishSend` preserves retry route.
        var clearAfterFinish = GramAttachmentRouteState()
        let batch2 = clearAfterFinish.beginSend(
            explicitDraftTo: builder.from, replyTo: "gram-scout-1", text: initialDraft
        )
        XCTAssertTrue(clearAfterFinish.consumeDraftForSend(batch: batch2, currentDraft: initialDraft))
        XCTAssertFalse(
            clearAfterFinish.finishSend(
                batch: batch2, succeeded: false, hasRemainingAttachments: true,
                clearedDraft: true, text: ""
            )
        )
        clearAfterFinish.observeDraftDestination(GramDraftAddress.classify("", agents: agents).route, text: "")
        XCTAssertEqual(clearAfterFinish.preservedRecipient(forReplyTo: "gram-scout-1"), builder.from)
        XCTAssertEqual(
            clearAfterFinish.beginSend(explicitDraftTo: nil, replyTo: "gram-scout-1", text: "").route.to,
            builder.from
        )

        // 3. Plain retry text with no @mention after partial failure preserves the retry destination.
        var plainRetryState = GramAttachmentRouteState()
        let batchRetry = plainRetryState.beginSend(
            explicitDraftTo: builder.from, replyTo: nil, text: initialDraft
        )
        XCTAssertTrue(plainRetryState.consumeDraftForSend(batch: batchRetry, currentDraft: initialDraft))
        plainRetryState.observeDraftDestination(GramDraftAddress.classify("", agents: agents).route, text: "")
        plainRetryState.finishSend(
            batch: batchRetry, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: ""
        )
        let plainRetry = GramDraftAddress.classify("Trying file 2 again", agents: agents)
        XCTAssertEqual(plainRetry.route, .queue)
        plainRetryState.observeDraftDestination(plainRetry.route, text: "Trying file 2 again")
        XCTAssertEqual(plainRetryState.preservedRecipient(forReplyTo: nil), builder.from)
        XCTAssertEqual(
            plainRetryState.beginSend(explicitDraftTo: nil, replyTo: nil, text: "Trying file 2 again").route.to,
            builder.from
        )

        // 4. Mention-placement or wording edit mid-send (#1215): both non-coalesced and
        // same-frame coalesced edits are NEVER clobbered by caption completion, so the edited
        // draft keeps @builder and retrying still routes to hetzner/builder!
        let movedDraft = "Please @builder Compare both files"
        let movedAddress = GramDraftAddress.classify(movedDraft, agents: agents)
        XCTAssertEqual(movedAddress.route, .agent(builder))

        var nonCoalesced = GramAttachmentRouteState()
        let batch3 = nonCoalesced.beginSend(
            explicitDraftTo: builder.from, replyTo: nil, text: initialDraft
        )
        nonCoalesced.observeDraftDestination(movedAddress.route, text: movedDraft)
        XCTAssertNotEqual(nonCoalesced.generation, batch3.generation)
        XCTAssertFalse(
            nonCoalesced.consumeDraftForSend(batch: batch3, currentDraft: movedDraft),
            "caption completion must never clear an owner-edited draft"
        )
        nonCoalesced.finishSend(
            batch: batch3, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: movedDraft
        )
        XCTAssertNil(nonCoalesced.preservedRecipient(forReplyTo: nil))
        // Retry uses the intact edited draft ("Please @builder ..."), still addressing hetzner/builder.
        let retryAfterMove = nonCoalesced.beginSend(
            explicitDraftTo: builder.from, replyTo: nil, text: movedDraft
        )
        XCTAssertEqual(retryAfterMove.route.to, builder.from)

        var coalesced = GramAttachmentRouteState()
        let batch4 = coalesced.beginSend(
            explicitDraftTo: builder.from, replyTo: nil, text: initialDraft
        )
        // Same-frame edit before `.onChange` ran: `consumeDraftForSend` catches the mismatch.
        XCTAssertFalse(
            coalesced.consumeDraftForSend(batch: batch4, currentDraft: movedDraft),
            "same-frame coalesced owner edit must not be clobbered by caption post"
        )
        XCTAssertNotEqual(coalesced.generation, batch4.generation)
        coalesced.finishSend(
            batch: batch4, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: movedDraft
        )
        XCTAssertNil(coalesced.preservedRecipient(forReplyTo: nil))
        XCTAssertEqual(
            coalesced.beginSend(explicitDraftTo: builder.from, replyTo: nil, text: movedDraft).route.to,
            builder.from
        )
    }

    func testOwnerRemovingAddressMidAttachmentSendInvalidatesRetryRoute() {
        let builder = GramRecipient(from: "hetzner/builder", name: "builder", machine: "hetzner")
        let agents = [builder]

        // P1 #1 repro: send report.txt + trace.txt with "@builder Compare both files".
        // While report.txt is pending, owner replaces draft with "Compare both files" (removing @builder).
        var state = GramAttachmentRouteState()
        let batch = state.beginSend(
            explicitDraftTo: builder.from, replyTo: nil, text: "@builder Compare both files"
        )

        let removedAddress = GramDraftAddress.classify("Compare both files", agents: agents)
        XCTAssertEqual(removedAddress.route, .queue)
        state.observeDraftDestination(removedAddress.route, text: "Compare both files")
        XCTAssertNotEqual(
            state.generation,
            batch.generation,
            "removing @builder while an attachment send is in flight must advance generation"
        )
        XCTAssertFalse(state.consumeDraftForSend(batch: batch, currentDraft: "Compare both files"))

        // report.txt posts and trace.txt fails transiently: stale hetzner/builder must NOT be restored.
        state.finishSend(
            batch: batch, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: "Compare both files"
        )
        XCTAssertNil(
            state.preservedRecipient(forReplyTo: nil),
            "removing @builder mid-send must not leave hetzner/builder active for retry"
        )

        // Tapping Send again without entering a new address must go to the shared queue.
        let retry = state.beginSend(explicitDraftTo: nil, replyTo: nil, text: "Compare both files")
        XCTAssertNil(retry.route.to, "retry after removing @builder must go to the shared queue")
    }

    func testOwnerRemovingAddressMidAttachmentSendFailSafeWithSnapshot() {
        let builder = GramRecipient(from: "hetzner/builder", name: "builder", machine: "hetzner")
        let agents = [builder]

        // Non-coalesced AND same-frame coalesced removal of @builder both protect the edited draft
        // and send the retry to the shared queue.
        var coalesced = GramAttachmentRouteState()
        let batch = coalesced.beginSend(
            explicitDraftTo: builder.from, replyTo: nil, text: "@builder Compare both files"
        )
        XCTAssertFalse(
            coalesced.consumeDraftForSend(batch: batch, currentDraft: "Compare both files"),
            "caption completion must not clear a draft where the owner removed @builder"
        )
        XCTAssertNotEqual(coalesced.generation, batch.generation)
        coalesced.finishSend(
            batch: batch, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: "Compare both files"
        )
        XCTAssertNil(coalesced.preservedRecipient(forReplyTo: nil))
        let retryRoute = GramDraftAddress.classify("Compare both files", agents: agents).route
        XCTAssertEqual(retryRoute, .queue)
        XCTAssertNil(
            coalesced.beginSend(explicitDraftTo: nil, replyTo: nil, text: "Compare both files").route.to
        )
    }

    func testTextOnlySendDestinationEditAdvancesGenerationAndPreservesReply() {
        let builder = GramRecipient(from: "hetzner/builder", name: "builder", machine: "hetzner")
        let ops = GramRecipient(from: "hetzner/ops", name: "ops", machine: "hetzner")
        let agents = [builder, ops]

        // P1 #2 repro: reply to g1 without attachments and send "@builder Please check".
        // While the post is pending, owner pastes "@ops Please check" without changing replyingTo.
        var state = GramAttachmentRouteState()
        state.observeDraftDestination(
            GramDraftAddress.classify("@builder Please check", agents: agents).route,
            text: "@builder Please check"
        )
        let sendGeneration = state.generation

        state.observeDraftDestination(
            GramDraftAddress.classify("@ops Please check", agents: agents).route,
            text: "@ops Please check"
        )
        XCTAssertNotEqual(
            state.generation,
            sendGeneration,
            "switching destination (@builder -> @ops) during a text-only send must advance generation so replyingTo is not cleared"
        )

        // Removing @builder during a text-only send must also advance generation.
        var removedState = GramAttachmentRouteState()
        removedState.observeDraftDestination(
            GramDraftAddress.classify("@builder Please check", agents: agents).route,
            text: "@builder Please check"
        )
        let removedSendGen = removedState.generation
        removedState.observeDraftDestination(
            GramDraftAddress.classify("Please check", agents: agents).route,
            text: "Please check"
        )
        XCTAssertNotEqual(
            removedState.generation,
            removedSendGen,
            "removing @builder during a text-only send must advance generation so replyingTo is not cleared"
        )

        // Making no route edit leaves generation unchanged so completion clears replyingTo.
        var unchangedState = GramAttachmentRouteState()
        unchangedState.observeDraftDestination(
            GramDraftAddress.classify("@builder Please check", agents: agents).route,
            text: "@builder Please check"
        )
        let unchangedGen = unchangedState.generation
        unchangedState.observeDraftDestination(
            GramDraftAddress.classify("@builder Please check", agents: agents).route,
            text: "@builder Please check"
        )
        XCTAssertEqual(
            unchangedState.generation,
            unchangedGen,
            "unchanged text-only send keeps generation so completion clears replyingTo"
        )
    }

    func testTextOnlySendSnapshotProtectsEditedDraftAndReplyAcrossCoalescedEdits() {
        let builder = GramRecipient(from: "hetzner/builder", name: "builder", machine: "hetzner")
        let ops = GramRecipient(from: "hetzner/ops", name: "ops", machine: "hetzner")
        let agents = [builder, ops]

        // 1. Owner pastes "@ops Please check" while text-only reply to g1 is in flight:
        // neither draft nor replyingTo is cleared when the old post succeeds.
        var switched = GramAttachmentRouteState()
        let batch1 = switched.beginSend(
            explicitDraftTo: builder.from, replyTo: "g1",
            text: "@builder Please check", preservePending: false
        )
        switched.observeDraftDestination(
            GramDraftAddress.classify("@ops Please check", agents: agents).route,
            text: "@ops Please check"
        )
        XCTAssertFalse(switched.consumeDraftForSend(batch: batch1, currentDraft: "@ops Please check"))
        XCTAssertFalse(
            switched.finishSend(
                batch: batch1, succeeded: true, hasRemainingAttachments: false,
                clearedDraft: false, text: "@ops Please check"
            ),
            "old text-only post completion must NOT clear replyingTo after owner switched to @ops"
        )

        // 2. Same-frame coalesced edit (before `.onChange` ran) is caught by `consumeDraftForSend`.
        var coalesced = GramAttachmentRouteState()
        let batch2 = coalesced.beginSend(
            explicitDraftTo: builder.from, replyTo: "g1",
            text: "@builder Please check", preservePending: false
        )
        XCTAssertFalse(coalesced.consumeDraftForSend(batch: batch2, currentDraft: "@ops Please check"))
        XCTAssertFalse(
            coalesced.finishSend(
                batch: batch2, succeeded: true, hasRemainingAttachments: false,
                clearedDraft: false, text: "@ops Please check"
            )
        )

        // 3. Unedited text-only send DOES clear draft and DOES consume replyingTo.
        var unchanged = GramAttachmentRouteState()
        let batch3 = unchanged.beginSend(
            explicitDraftTo: builder.from, replyTo: "g1",
            text: "@builder Please check", preservePending: false
        )
        XCTAssertTrue(unchanged.consumeDraftForSend(batch: batch3, currentDraft: "@builder Please check"))
        XCTAssertTrue(
            unchanged.finishSend(
                batch: batch3, succeeded: true, hasRemainingAttachments: false,
                clearedDraft: true, text: ""
            ),
            "unedited text-only send completion must clear replyingTo"
        )
        unchanged.observeDraftDestination(GramDraftAddress.classify("", agents: agents).route, text: "")

        // 4. Failed text-only send cleans up inFlight and never consumes replyingTo;
        // text-only beginSend also never inherits a stale pending attachment route.
        var failed = GramAttachmentRouteState()
        let staleBatch = failed.beginSend(
            explicitDraftTo: builder.from, replyTo: "g1", text: "@builder file"
        )
        XCTAssertTrue(failed.consumeDraftForSend(batch: staleBatch, currentDraft: "@builder file"))
        failed.finishSend(
            batch: staleBatch, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: ""
        )
        XCTAssertEqual(failed.preservedRecipient(forReplyTo: "g1"), builder.from)

        let textBatch = failed.beginSend(
            explicitDraftTo: nil, replyTo: "g1", text: "plain reply", preservePending: false
        )
        XCTAssertNil(textBatch.route.to, "text-only send must never inherit a stale pending attachment recipient")
        XCTAssertFalse(
            failed.finishSend(
                batch: textBatch, succeeded: false, hasRemainingAttachments: false,
                clearedDraft: false, text: "plain reply"
            )
        )
        XCTAssertNil(failed.preservedRecipient(forReplyTo: "g1"))
    }

    func testTemporaryLeadingTypoRetainsPickedSameNameAgent() {
        let londonScout = GramRecipient(from: "london/scout", name: "scout", machine: "london")
        let parisScout = GramRecipient(from: "paris/scout", name: "scout", machine: "paris")
        let ops = GramRecipient(from: "hetzner/ops", name: "ops", machine: "hetzner")
        let agents = [londonScout, parisScout, ops]

        // P2 (#1230) repro: pick london/scout for "Please @scout check the logs".
        let initial = GramDraftAddress.classify(
            "Please @scout check the logs", agents: agents, pickedAgent: londonScout
        )
        XCTAssertEqual(initial.route, .agent(londonScout))
        XCTAssertEqual(initial.retainedPickedAgent, londonScout)

        // Insert "@typo " at the start: draft becomes .unknown("typo") (Send blocked),
        // while retainedPickedAgent stays london/scout because "@scout" is untouched.
        let withTypo = GramDraftAddress.classify(
            "@typo Please @scout check the logs", agents: agents, pickedAgent: initial.retainedPickedAgent
        )
        XCTAssertEqual(withTypo.route, .unknown("typo"))
        XCTAssertNil(withTypo.accent)
        XCTAssertEqual(
            withTypo.retainedPickedAgent,
            londonScout,
            "a separate leading @typo must not erase the picked exact agent for an unchanged @scout"
        )

        // Delete "@typo " without touching "@scout": london/scout is restored cleanly.
        let restored = GramDraftAddress.classify(
            "Please @scout check the logs", agents: agents, pickedAgent: withTypo.retainedPickedAgent
        )
        XCTAssertEqual(restored.route, .agent(londonScout))
        XCTAssertEqual(restored.retainedPickedAgent, londonScout)
        XCTAssertNotNil(restored.accent)

        // A bare leading "@ " also blocks Send while preserving london/scout.
        let bareAt = GramDraftAddress.classify(
            "@ Please @scout check the logs", agents: agents, pickedAgent: londonScout
        )
        XCTAssertEqual(bareAt.route, .unknown(""))
        XCTAssertEqual(bareAt.retainedPickedAgent, londonScout)

        // Mutating @scout itself, replacing it with another known agent, or deleting it clears the pick.
        let mutatedScout = GramDraftAddress.classify(
            "@scoutx check the logs", agents: agents, pickedAgent: londonScout
        )
        XCTAssertEqual(mutatedScout.route, .unknown("scoutx"))
        XCTAssertNil(mutatedScout.retainedPickedAgent)

        let replacedByOps = GramDraftAddress.classify(
            "@ops Please @scout check the logs", agents: agents, pickedAgent: londonScout
        )
        XCTAssertEqual(replacedByOps.route, .agent(ops))
        XCTAssertNil(replacedByOps.retainedPickedAgent)

        let removedScout = GramDraftAddress.classify(
            "Please check the logs", agents: agents, pickedAgent: londonScout
        )
        XCTAssertEqual(removedScout.route, .queue)
        XCTAssertNil(removedScout.retainedPickedAgent)
    }

    func testGramMentionKnownNamesDeduplicatesCaseInsensitively() {
        let londonScout = GramRecipient(from: "london/scout", name: "Scout", machine: "london")
        let parisScout = GramRecipient(from: "paris/scout", name: "scout", machine: "paris")
        let ops = GramRecipient(from: "hetzner/ops", name: "ops", machine: "hetzner")
        let agents = [londonScout, parisScout, ops]

        let names = GramMention.knownNames(for: agents)
        XCTAssertEqual(names, ["Scout", "ops"])
        XCTAssertEqual(
            GramMention.unaddressed("@scout check @ops", knownNames: names),
            "check"
        )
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
        let batch1 = state.beginSend(explicitDraftTo: builder.from, replyTo: nil, text: "@builder files")
        XCTAssertTrue(state.consumeDraftForSend(batch: batch1, currentDraft: "@builder files"))
        state.observeDraftDestination(.queue, text: "")
        state.finishSend(
            batch: batch1, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: ""
        )
        XCTAssertEqual(state.preservedRecipient(forReplyTo: nil), builder.from)

        state.observeDraftDestination(typoAddress.route, text: "@typo Please ask @builder")
        XCTAssertNil(
            state.preservedRecipient(forReplyTo: nil),
            "@typo Please ask @builder must clear preserved route just as it blocks Send"
        )

        // 2. Ambiguous @scout (two agents share name, none picked) clears preserved route.
        let ambiguousAddress = GramDraftAddress.classify("@scout check logs", agents: agents)
        XCTAssertEqual(ambiguousAddress.route, .ambiguous("scout"))

        let batch2 = state.beginSend(explicitDraftTo: londonScout.from, replyTo: nil, text: "@scout files")
        XCTAssertTrue(state.consumeDraftForSend(batch: batch2, currentDraft: "@scout files"))
        state.observeDraftDestination(.queue, text: "")
        state.finishSend(
            batch: batch2, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: ""
        )
        XCTAssertEqual(state.preservedRecipient(forReplyTo: nil), londonScout.from)

        // With pickedAgent matching london/scout, a non-leading @scout keeps london/scout.
        let pickedSame = GramDraftAddress.classify(
            "Please @scout check logs", agents: agents, pickedAgent: londonScout
        )
        XCTAssertEqual(pickedSame.route, .agent(londonScout))
        state.observeDraftDestination(pickedSame.route, text: "Please @scout check logs")
        XCTAssertEqual(state.preservedRecipient(forReplyTo: nil), londonScout.from)

        // Without a pick, @scout is ambiguous and clears the preserved route.
        state.observeDraftDestination(ambiguousAddress.route, text: "@scout check logs")
        XCTAssertNil(state.preservedRecipient(forReplyTo: nil))

        // 3. Explicit override (@ops) clears preserved route, and deleting back to "" keeps nil.
        let batch3 = state.beginSend(explicitDraftTo: builder.from, replyTo: nil, text: "@builder files")
        XCTAssertTrue(state.consumeDraftForSend(batch: batch3, currentDraft: "@builder files"))
        state.observeDraftDestination(.queue, text: "")
        state.finishSend(
            batch: batch3, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: ""
        )
        XCTAssertEqual(state.preservedRecipient(forReplyTo: nil), builder.from)

        let overrideOps = GramDraftAddress.classify("@ops take over", agents: agents)
        XCTAssertEqual(overrideOps.route, .agent(ops))
        state.observeDraftDestination(overrideOps.route, text: "@ops take over")
        XCTAssertNil(state.preservedRecipient(forReplyTo: nil))

        state.observeDraftDestination(GramDraftAddress.classify("", agents: agents).route, text: "")
        XCTAssertNil(
            state.preservedRecipient(forReplyTo: nil),
            "deleting @ops back to empty must stay nil (shared queue)"
        )
        XCTAssertNil(state.beginSend(explicitDraftTo: nil, replyTo: nil, text: "").route.to)

        // 4. Switching destination while a batch is in flight invalidates the batch so
        // finishSend cannot write stale hetzner/builder back.
        var inFlight = GramAttachmentRouteState()
        let batch4 = inFlight.beginSend(explicitDraftTo: builder.from, replyTo: nil, text: "@builder files")
        inFlight.observeDraftDestination(overrideOps.route, text: "@ops take over")
        XCTAssertNotEqual(inFlight.generation, batch4.generation)
        inFlight.finishSend(
            batch: batch4, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: "@ops take over"
        )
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

    func testPlainTextCaptionEditDuringPendingRetryPreservesRecipient() {
        let builder = GramRecipient(from: "hetzner/builder", name: "builder", machine: "hetzner")
        let ops = GramRecipient(from: "hetzner/ops", name: "ops", machine: "hetzner")
        let agents = [builder, ops]

        // 1. Send report.txt + trace.txt to @builder; report.txt posts and clears draft, trace.txt fails.
        var state = GramAttachmentRouteState()
        let initialBatch = state.beginSend(
            explicitDraftTo: builder.from, replyTo: nil, text: "@builder Compare both files"
        )
        XCTAssertTrue(state.consumeDraftForSend(batch: initialBatch, currentDraft: "@builder Compare both files"))
        state.observeDraftDestination(GramDraftAddress.classify("", agents: agents).route, text: "")
        state.finishSend(
            batch: initialBatch, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: ""
        )
        XCTAssertEqual(state.preservedRecipient(forReplyTo: nil), builder.from)

        // 2. Owner enters plain caption "Remaining file" and taps Send to retry trace.txt.
        let retryDraft = "Remaining file"
        let retryAddress = GramDraftAddress.classify(retryDraft, agents: agents)
        XCTAssertEqual(retryAddress.route, .queue)
        state.observeDraftDestination(retryAddress.route, text: retryDraft)
        let retryBatch = state.beginSend(explicitDraftTo: nil, replyTo: nil, text: retryDraft)
        XCTAssertEqual(retryBatch.route.to, builder.from)

        // 3. While the retry is pending, owner edits ONLY the caption (still no @mention).
        let editedDraft = "Remaining file for today"
        let editedAddress = GramDraftAddress.classify(editedDraft, agents: agents)
        XCTAssertEqual(editedAddress.route, .queue)
        state.observeDraftDestination(editedAddress.route, text: editedDraft)

        // Effective recipient is unchanged, so preserved @builder stays active while the edited caption is protected.
        XCTAssertEqual(
            state.preservedRecipient(forReplyTo: nil),
            builder.from,
            "plain-text caption edit during a pending retry must NOT clear preserved @builder"
        )
        XCTAssertFalse(
            state.consumeDraftForSend(batch: retryBatch, currentDraft: editedDraft),
            "edited caption must NOT be cleared if a post completes"
        )

        // 4. Retry fails again -> preserved @builder must STILL be active for the next Send tap.
        state.finishSend(
            batch: retryBatch, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: false, text: editedDraft
        )
        XCTAssertEqual(
            state.preservedRecipient(forReplyTo: nil),
            builder.from,
            "failed retry after plain-text caption edit must keep preserved @builder"
        )
        let nextRetry = state.beginSend(explicitDraftTo: nil, replyTo: nil, text: editedDraft)
        XCTAssertEqual(
            nextRetry.route.to,
            builder.from,
            "retrying trace.txt with edited caption must still route to hetzner/builder, not shared queue"
        )

        // 5. Same-frame coalesced plain-text caption edit during pending retry also preserves @builder.
        state.finishSend(
            batch: nextRetry, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: false, text: "Remaining file for today (v2)"
        )
        XCTAssertEqual(state.preservedRecipient(forReplyTo: nil), builder.from)

        // 6. Replacing the destination with @ops or explicitly clearing the preserved recipient
        // during a pending retry STILL invalidates preserved @builder.
        let opsRetry = state.beginSend(
            explicitDraftTo: nil, replyTo: nil, text: "Remaining file for today (v2)"
        )
        state.observeDraftDestination(
            GramDraftAddress.classify("@ops Remaining file", agents: agents).route,
            text: "@ops Remaining file"
        )
        XCTAssertNil(state.preservedRecipient(forReplyTo: nil))
        state.finishSend(
            batch: opsRetry, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: false, text: "@ops Remaining file"
        )
        XCTAssertNil(state.preservedRecipient(forReplyTo: nil))

        // Explicit Clear recipient banner during a pending retry clears preserved @builder
        // without blocking consumption of an already-posted caption.
        var clearState = GramAttachmentRouteState()
        let first = clearState.beginSend(explicitDraftTo: builder.from, replyTo: nil, text: "@builder files")
        XCTAssertTrue(clearState.consumeDraftForSend(batch: first, currentDraft: "@builder files"))
        clearState.observeDraftDestination(.queue, text: "")
        clearState.finishSend(
            batch: first, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: ""
        )
        let second = clearState.beginSend(explicitDraftTo: nil, replyTo: nil, text: "Remaining file")
        clearState.clearPreservedRecipient()
        XCTAssertNil(clearState.preservedRecipient(forReplyTo: nil))
        XCTAssertTrue(
            clearState.consumeDraftForSend(batch: second, currentDraft: "Remaining file"),
            "clearing preserved recipient without editing text still consumes an already-posted caption"
        )
        clearState.finishSend(
            batch: second, succeeded: false, hasRemainingAttachments: true,
            clearedDraft: true, text: ""
        )
        XCTAssertNil(clearState.preservedRecipient(forReplyTo: nil))
    }

    func testCancellingReplyDuringPendingMultiFileSendStillConsumesPostedCaption() {
        let builder = GramRecipient(from: "hetzner/builder", name: "builder", machine: "hetzner")
        let agents = [builder]
        let caption = "The review notes are attached"

        // 1. Reply to g1 with report.txt + trace.txt and caption; tap Send.
        var state = GramAttachmentRouteState()
        let batch = state.beginSend(explicitDraftTo: nil, replyTo: "g1", text: caption)

        // 2. While report.txt is pending, owner taps Cancel reply WITHOUT editing the caption text.
        state.invalidateReply()

        // 3. report.txt posts to g1 -> caption was already posted and MUST be consumed/cleared!
        XCTAssertTrue(
            state.consumeDraftForSend(batch: batch, currentDraft: caption),
            "cancelling reply without editing text must still consume the already-posted caption"
        )
        state.observeDraftDestination(GramDraftAddress.classify("", agents: agents).route, text: "")

        // 4. trace.txt fails -> cancelled reply is neither resurrected nor restored; retry has empty caption.
        XCTAssertFalse(
            state.finishSend(
                batch: batch, succeeded: false, hasRemainingAttachments: true,
                clearedDraft: true, text: ""
            )
        )
        XCTAssertNil(state.preservedRecipient(forReplyTo: nil))
        XCTAssertNil(state.preservedRecipient(forReplyTo: "g1"))
        let retry = state.beginSend(explicitDraftTo: nil, replyTo: nil, text: "")
        XCTAssertNil(retry.route.replyTo)
        XCTAssertNil(retry.route.to)

        // 5. Same cancel-reply scenario with explicit @builder override: posted caption is still
        // consumed, while neither @builder nor g1 is resurrected on trace.txt failure.
        var directed = GramAttachmentRouteState()
        let directedCaption = "@builder The review notes are attached"
        let directedBatch = directed.beginSend(
            explicitDraftTo: builder.from, replyTo: "g1", text: directedCaption
        )
        directed.invalidateReply()
        XCTAssertTrue(directed.consumeDraftForSend(batch: directedBatch, currentDraft: directedCaption))
        directed.observeDraftDestination(.queue, text: "")
        XCTAssertFalse(
            directed.finishSend(
                batch: directedBatch, succeeded: false, hasRemainingAttachments: true,
                clearedDraft: true, text: ""
            )
        )
        XCTAssertNil(directed.preservedRecipient(forReplyTo: nil))
        XCTAssertNil(directed.preservedRecipient(forReplyTo: "g1"))

        // 6. If the owner cancels reply AND edits the text before report.txt posts,
        // the edited draft is protected from clearing.
        var editedAfterCancel = GramAttachmentRouteState()
        let editedBatch = editedAfterCancel.beginSend(explicitDraftTo: nil, replyTo: "g1", text: caption)
        editedAfterCancel.invalidateReply()
        editedAfterCancel.observeDraftDestination(.queue, text: "New unrelated note")
        XCTAssertFalse(
            editedAfterCancel.consumeDraftForSend(batch: editedBatch, currentDraft: "New unrelated note"),
            "editing text after cancelling reply must protect the new draft"
        )

        // 7. Switching reply target (g1 -> g2) during a pending text-only reply without editing
        // text still consumes the already-posted text while preserving g2 as replyingTo.
        var switchedReply = GramAttachmentRouteState()
        let textBatch = switchedReply.beginSend(
            explicitDraftTo: nil, replyTo: "g1", text: "Sounds good", preservePending: false
        )
        switchedReply.invalidateReply()
        XCTAssertTrue(switchedReply.consumeDraftForSend(batch: textBatch, currentDraft: "Sounds good"))
        XCTAssertFalse(
            switchedReply.finishSend(
                batch: textBatch, succeeded: true, hasRemainingAttachments: false,
                clearedDraft: true, text: ""
            ),
            "completing the g1 reply must NOT clear the newly selected g2 reply"
        )
    }
}
