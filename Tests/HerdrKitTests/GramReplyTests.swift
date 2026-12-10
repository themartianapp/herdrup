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

        // Dictionary lookup overload (used by feed render snapshot) matches array lookup.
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
        XCTAssertEqual(ownDirect.replyBannerTitle(), "Replying to You → alpha")
        XCTAssertEqual(ownDirect.replyBannerTitle(explicitRecipient: "hetzner/builder"), "Replying to You → @builder")
        XCTAssertEqual(ownDirect.replyPlaceholderTarget, "alpha")

        let ownQueue = GramMessage(
            id: "g-own-q", direction: .ownerToAgent, from: "owner",
            text: "anybody?", createdUnixMs: 2, readByOwner: true
        )
        XCTAssertEqual(ownQueue.replyBannerTitle(), "Replying to You")
        XCTAssertEqual(ownQueue.replyBannerTitle(explicitRecipient: "builder"), "Replying to You → @builder")
        XCTAssertEqual(ownQueue.replyPlaceholderTarget, "You")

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

    // MARK: - PendingAttachmentRoute (multi-attachment retry preservation & notify deduplication)

    func testPendingAttachmentRoutePreservesExplicitRecipientAcrossRetryAndDeduplicatesNotify() {
        // Initial multi-attachment reply to scout with explicit @builder.
        var route = PendingAttachmentRoute.resolve(
            existing: nil, explicitDraftTo: "hetzner/builder", replyTo: "gram-scout-1"
        )
        XCTAssertEqual(route.to, "hetzner/builder")
        XCTAssertEqual(route.replyTo, "gram-scout-1")
        XCTAssertFalse(route.alreadyNotified)
        XCTAssertNil(route.notifyParameter(supportsGramReply: true), "first attachment notifies normally")

        // File 1 succeeds and clears draft (removing @builder). File 2 fails transiently.
        route.markPosted()
        XCTAssertEqual(route.notifyParameter(supportsGramReply: true), false)
        XCTAssertNil(route.notifyParameter(supportsGramReply: false), "legacy daemons must not receive notify")

        // User retries with empty draft (explicitDraftTo == nil): must still route to builder, NOT scout!
        let retryRoute = PendingAttachmentRoute.resolve(
            existing: route, explicitDraftTo: nil, replyTo: "gram-scout-1"
        )
        XCTAssertEqual(retryRoute.to, "hetzner/builder")
        XCTAssertEqual(retryRoute.replyTo, "gram-scout-1")
        XCTAssertTrue(retryRoute.alreadyNotified)
        XCTAssertEqual(retryRoute.notifyParameter(supportsGramReply: true), false)

        // If the user explicitly types a DIFFERENT @recipient before retrying, override and re-enable notify.
        let overrideRoute = PendingAttachmentRoute.resolve(
            existing: route, explicitDraftTo: "hetzner/other", replyTo: "gram-scout-1"
        )
        XCTAssertEqual(overrideRoute.to, "hetzner/other")
        XCTAssertEqual(overrideRoute.replyTo, "gram-scout-1")
        XCTAssertFalse(overrideRoute.alreadyNotified)
        XCTAssertNil(overrideRoute.notifyParameter(supportsGramReply: true))

        // Cancelling reply / clearing pendingAttachmentRoute resets route cleanly.
        let afterCancel = PendingAttachmentRoute.resolve(
            existing: nil, explicitDraftTo: nil, replyTo: nil
        )
        XCTAssertNil(afterCancel.to)
        XCTAssertNil(afterCancel.replyTo)
        XCTAssertFalse(afterCancel.alreadyNotified)
        XCTAssertNil(afterCancel.notifyParameter(supportsGramReply: true))

        // Shared-queue multi-attachment batch never sends notify: false (nothing to notify).
        var queueRoute = PendingAttachmentRoute.resolve(existing: nil, explicitDraftTo: nil, replyTo: nil)
        queueRoute.markPosted()
        XCTAssertNil(queueRoute.notifyParameter(supportsGramReply: true))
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
}
