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
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.accountStatement(.signedOut)), .signedOut)
        XCTAssertEqual(GuestShareFailureState.classify(GuestError.refused(.accountRequired)), .signedOut)
        XCTAssertEqual(GuestShareFailureState.classify(AccountError.signedOut), .signedOut)
        XCTAssertEqual(GuestShareFailureState.classify(AccountStatementFailure.signedOut), .signedOut)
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

    func testRuntimeSignedOutPeerIDCollapsesEvenIfAccountBoundFlagWasFalse() {
        let peer = access(id: "g-legacy", agent: "legacy", accountBound: false)
        let partition = SharedMachineHomePartition(peers: [peer], accountSignedIn: false, signedOutPeerIDs: [peer.id])
        XCTAssertTrue(partition.activePeers.isEmpty)
        XCTAssertEqual(partition.signedOutPeers.map(\.guestID), ["g-legacy"])
        XCTAssertTrue(partition.showsSignedOutNotice)
    }

    func testGroupByMachinePartitionsEachMachineIndependently() {
        let machineA = endpoint(hostID: "HostAAAAAAAAAAAAAAAAAA", keyByte: 1)
        let machineB = endpoint(hostID: "HostBBBBBBBBBBBBBBBBBB", keyByte: 2)
        let peers = [
            access(id: "a1", agent: "a1", endpoint: machineA, accountBound: true),
            access(id: "b1", agent: "b1", endpoint: machineB, accountBound: false),
            access(id: "a2", agent: "a2", endpoint: machineA, accountBound: true),
            access(id: "b2", agent: "b2", endpoint: machineB, accountBound: true),
        ]

        let groups = SharedMachineHomePartition.groupByMachine(peers: peers, accountSignedIn: false)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].machine, SharedMachineHomePartition.MachineKey(machineA))
        XCTAssertTrue(groups[0].partition.activePeers.isEmpty)
        XCTAssertEqual(groups[0].partition.signedOutPeers.map(\.guestID), ["a1", "a2"])
        XCTAssertTrue(groups[0].partition.showsSignedOutNotice)

        XCTAssertEqual(groups[1].machine, SharedMachineHomePartition.MachineKey(machineB))
        XCTAssertEqual(groups[1].partition.activePeers.map(\.guestID), ["b1"])
        XCTAssertEqual(groups[1].partition.signedOutPeers.map(\.guestID), ["b2"])
        XCTAssertTrue(groups[1].partition.showsSignedOutNotice)
    }
}
