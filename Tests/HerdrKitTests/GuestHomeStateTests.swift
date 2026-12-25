import XCTest
@testable import HerdrKit

final class GuestHomeStateTests: XCTestCase {
    private func endpoint(hostID: String = "HostAAAAAAAAAAAAAAAAAA", keyByte: UInt8 = 7) -> RelayEndpoint {
        RelayEndpoint(
            relay: URL(string: "https://relay.herdrup.dev")!,
            hostID: hostID,
            hostPublicKey: Data(repeating: keyByte, count: 32)
        )
    }

    private func access(id: String, agent: String, endpoint: RelayEndpoint? = nil, accountBound: Bool) -> GuestAccess {
        GuestAccess(
            guestID: id,
            guestName: "guest",
            machineLabel: "studio",
            ownerName: "owner",
            agentName: agent,
            agentTarget: "w1-\(id)",
            endpoint: endpoint ?? self.endpoint(),
            acceptedAt: Date(timeIntervalSince1970: 1_800_000_000),
            accountBound: accountBound
        )
    }

    private func syncedShare(id: String, agent: String, endpoint: RelayEndpoint? = nil) -> AccountShare {
        AccountShare(
            guestID: id,
            endpoint: endpoint ?? self.endpoint(),
            agentName: agent,
            ownerName: "owner",
            machineLabel: "studio"
        )
    }

    // MARK: Error state classification

    func testSignedOutErrorsClassifyAsSignedOutNotFailed() {
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.accountStatement(.signedOut), accountSignedIn: false), .signedOut)
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.refused(.accountRequired), accountSignedIn: false), .signedOut)
        XCTAssertEqual(GuestShareFailureState.classify(AccountError.signedOut, accountSignedIn: false), .signedOut)
        XCTAssertEqual(GuestShareFailureState.classify(AccountStatementFailure.signedOut, accountSignedIn: false), .signedOut)
    }

    func testAccountRequiredWhileSignedInIsAccountCheckFailedNotSignedOut() {
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.refused(.accountRequired), accountSignedIn: true),
                       .accountCheckFailed)
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.refused(.accountRequired), accountSignedIn: false),
                       .signedOut)
    }

    func testOtherErrorsKeepTheirOwnStates() {
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.hostOffline), .offline)
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.revoked), .lost)
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.refused(.deviceRemoved)), .lost)
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.refused(.unknown)), .lost)
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.accountStatement(.unreachable)), .failed)
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.accountStatement(.refused("rate_limited"))), .failed)
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.hostBusy), .failed)
        XCTAssertEqual(GuestShareFailureState.classify(URLError(.timedOut)), .failed)
    }

    // MARK: Machine home partitioning

    func testNineAccountBoundSharesOnOneMachineCollapseIntoOneSignedOutNotice() {
        let peers = (1...9).map { i in access(id: "g-\(i)", agent: "agent-\(i)", accountBound: true) }

        let signedOut = SharedMachineHomePartition(peers: peers, accountSignedIn: false)
        XCTAssertTrue(signedOut.activePeers.isEmpty)
        XCTAssertEqual(signedOut.signedOutPeers.count, 9)
        XCTAssertTrue(signedOut.showsSignedOutNotice)

        // Signing back in restores all 9 shares and clears the notice.
        let signedIn = SharedMachineHomePartition(peers: peers, accountSignedIn: true)
        XCTAssertEqual(signedIn.activePeers.count, 9)
        XCTAssertTrue(signedIn.signedOutPeers.isEmpty)
        XCTAssertFalse(signedIn.showsSignedOutNotice)
    }

    func testDeviceOnlySharesStayActiveAlongsideOneSignedOutNotice() {
        let deviceOnly = access(id: "g-local", agent: "local-agent", accountBound: false)
        let bound1 = access(id: "g-acct-1", agent: "acct-1", accountBound: true)
        let bound2 = access(id: "g-acct-2", agent: "acct-2", accountBound: true)

        let partition = SharedMachineHomePartition(peers: [deviceOnly, bound1, bound2], accountSignedIn: false)
        XCTAssertEqual(partition.activePeers.map(\.guestID), ["g-local"])
        XCTAssertEqual(partition.signedOutPeers.map(\.guestID), ["g-acct-1", "g-acct-2"])
        XCTAssertTrue(partition.showsSignedOutNotice)
    }

    func testOnlyDeviceOnlySharesShowNoSignedOutNotice() {
        let peers = [
            access(id: "g-1", agent: "a1", accountBound: false),
            access(id: "g-2", agent: "a2", accountBound: false),
        ]
        let partition = SharedMachineHomePartition(peers: peers, accountSignedIn: false)
        XCTAssertEqual(partition.activePeers.count, 2)
        XCTAssertTrue(partition.signedOutPeers.isEmpty)
        XCTAssertFalse(partition.showsSignedOutNotice)
    }

    func testUnopenedSyncedSharesCollapseIntoSignedOutNoticeWhenSignedOut() {
        let deviceOnly = access(id: "g-local", agent: "local-agent", accountBound: false)
        let synced = [syncedShare(id: "g-sync-1", agent: "sync-1"), syncedShare(id: "g-sync-2", agent: "sync-2")]

        let signedOut = SharedMachineHomePartition(peers: [deviceOnly], synced: synced, accountSignedIn: false)
        XCTAssertEqual(signedOut.activePeers.map(\.guestID), ["g-local"])
        XCTAssertTrue(signedOut.activeSynced.isEmpty)
        XCTAssertEqual(signedOut.signedOutSynced.map(\.guestID), ["g-sync-1", "g-sync-2"])
        XCTAssertTrue(signedOut.showsSignedOutNotice)

        let signedIn = SharedMachineHomePartition(peers: [deviceOnly], synced: synced, accountSignedIn: true)
        XCTAssertEqual(signedIn.activePeers.map(\.guestID), ["g-local"])
        XCTAssertEqual(signedIn.activeSynced.map(\.guestID), ["g-sync-1", "g-sync-2"])
        XCTAssertTrue(signedIn.signedOutSynced.isEmpty)
        XCTAssertFalse(signedIn.showsSignedOutNotice)
    }

    func testRuntimeSignedOutPeerIDCollapsesOnlyWhileSignedOut() {
        let peer = access(id: "g-legacy", agent: "legacy", accountBound: false)
        let signedOut = SharedMachineHomePartition(peers: [peer], accountSignedIn: false, signedOutPeerIDs: [peer.id])
        XCTAssertTrue(signedOut.activePeers.isEmpty)
        XCTAssertEqual(signedOut.signedOutPeers.map(\.guestID), ["g-legacy"])
        XCTAssertTrue(signedOut.showsSignedOutNotice)

        // Signed in: never collapse into "You're signed out", even if signedOutPeerIDs contains the peer.
        let signedIn = SharedMachineHomePartition(peers: [peer], accountSignedIn: true, signedOutPeerIDs: [peer.id])
        XCTAssertEqual(signedIn.activePeers.map(\.guestID), ["g-legacy"])
        XCTAssertTrue(signedIn.signedOutPeers.isEmpty)
        XCTAssertFalse(signedIn.showsSignedOutNotice)
    }

    func testHeldPeerStaysActiveWhenSessionEndsUntilPaneCloses() {
        let bound1 = access(id: "g-acct-1", agent: "acct-1", accountBound: true)
        let bound2 = access(id: "g-acct-2", agent: "acct-2", accountBound: true)

        // Pane is open on bound1 while the session ends: bound1 stays mounted so its draft survives,
        // while bound2 collapses into the single signed-out notice.
        let whileOpen = SharedMachineHomePartition(
            peers: [bound1, bound2],
            accountSignedIn: false,
            heldPeerIDs: [bound1.id]
        )
        XCTAssertEqual(whileOpen.activePeers.map(\.guestID), ["g-acct-1"])
        XCTAssertEqual(whileOpen.signedOutPeers.map(\.guestID), ["g-acct-2"])
        XCTAssertTrue(whileOpen.showsSignedOutNotice)

        // Once the pane closes and releases its hold, bound1 joins the signed-out notice too.
        let afterClose = SharedMachineHomePartition(
            peers: [bound1, bound2],
            accountSignedIn: false,
            heldPeerIDs: []
        )
        XCTAssertTrue(afterClose.activePeers.isEmpty)
        XCTAssertEqual(afterClose.signedOutPeers.map(\.guestID), ["g-acct-1", "g-acct-2"])
        XCTAssertTrue(afterClose.showsSignedOutNotice)
    }
}
