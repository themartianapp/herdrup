import Foundation
import HerdrKit
import XCTest
@testable import Herdr

@MainActor
final class PromptLogStoreTests: XCTestCase {
    func testOpeningOrPollingRecoversAMissingMachineAndItsUnreadCount() async {
        for open in [true, false] {
            let client = HerdrClient(transport: PromptHistoryHost(directoryOffline: true))
            let store = PromptLogStore()
            await store.start(client: client, localLabel: "Home", peers: [], includeGuests: false)
            XCTAssertEqual(store.emptyText, "Couldn't load prompts")
            if open {
                await store.refreshOnOpen(client: client)
            } else {
                await store.poll(client: client)
            }
            XCTAssertNil(store.failureNote, "open: \(open)")
            XCTAssertEqual(store.badgeCount, 2, "open: \(open)")
        }
    }

    func testPollRetriesAPeerAfterItsUnsupportedReprobeFails() async {
        let client = HerdrClient(transport: PromptHistoryHost(directoryOffline: false))
        let store = PromptLogStore()
        await store.start(client: client, localLabel: "Home", peers: [], includeGuests: false)
        XCTAssertEqual(store.emptyText, "No recent prompts")
        await store.refreshOnOpen(client: client)
        XCTAssertEqual(store.failureNote, "Couldn't load prompts: Studio")
        await store.poll(client: client)
        XCTAssertNil(store.failureNote)
        XCTAssertEqual(store.badgeCount, 2)
    }
}

/// The saved peer has no agents on the roster. Only its prompt history has unread replies.
private actor PromptHistoryHost: HerdrTransport {
    private var directoryOffline: Bool
    private var peerErrors: [String]

    init(directoryOffline: Bool) {
        self.directoryOffline = directoryOffline
        peerErrors = directoryOffline ? [] : ["unsupported", "transport_error"]
    }

    func roundTrip(_ requestLine: String) async throws -> String {
        let request = try JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any]
        let params = request?["params"] as? [String: Any]
        switch request?["method"] as? String {
        case "ping":
            return #"{"id":"x","result":{"type":"pong","version":"0.9.5","protocol":22,"capabilities":{"prompt_log":true}}}"#
        case "machine.status":
            if directoryOffline {
                directoryOffline = false
                throw URLError(.notConnectedToInternet)
            }
            return #"{"id":"x","result":{"machines":{"studio":{"profile_id":"studio","display_label":"Studio","saved_state":"coordinated","federation_configured":true,"stale":false}}}}"#
        case "prompt_log.list":
            let peer = params?["machine"] as? String == "studio"
            if peer, !peerErrors.isEmpty {
                return #"{"id":"x","error":{"code":"\#(peerErrors.removeFirst())","message":"peer unavailable"}}"#
            }
            return #"{"id":"x","result":{"entries":[],"open":0,"unread":\#(peer ? 2 : 0),"revision":3}}"#
        default:
            throw URLError(.unsupportedURL)
        }
    }

    nonisolated func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
