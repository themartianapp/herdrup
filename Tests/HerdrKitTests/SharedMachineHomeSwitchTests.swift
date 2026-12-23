import Foundation
import XCTest
@testable import HerdrKit

final class SharedMachineHomeSwitchTests: XCTestCase {
    private static let shareA = "host-1/g-a"
    private static let shareB = "host-1/g-b"

    private static func agent(terminal: String, name: String) throws -> AgentInfo {
        let object: [String: Any] = [
            "pane_id": "",
            "terminal_id": terminal,
            "name": name,
            "agent": "claude",
            "agent_status": "idle",
        ]
        return try JSONDecoder().decode(AgentInfo.self, from: JSONSerialization.data(withJSONObject: object))
    }

    // MARK: - #1412: open pane survives a sync that would switch the home

    func testOpenPaneInSingleHomeSurvivesSyncAddingPeerOrSyncedShare() {
        var homeSwitch = SharedMachineHomeSwitch()
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA], syncedCount: 0), .single(Self.shareA))

        homeSwitch.setHold(true, for: Self.shareA, inSingleHome: true)

        // Sync adds a second live share: one-share home stays mounted while the pane is open.
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA, Self.shareB], syncedCount: 0), .single(Self.shareA))
        // Sync adds an unopened account share: one-share home still stays mounted.
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA], syncedCount: 1), .single(Self.shareA))

        // Closing the pane lets the deferred switch to the machine list happen.
        homeSwitch.setHold(false, for: Self.shareA, inSingleHome: true)
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA, Self.shareB], syncedCount: 0), .list)
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA], syncedCount: 1), .list)
    }

    func testOpenPaneOnMachineListSurvivesSyncDroppingOtherShare() {
        var homeSwitch = SharedMachineHomeSwitch()
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA, Self.shareB], syncedCount: 0), .list)

        homeSwitch.setHold(true, for: Self.shareA, inSingleHome: false)

        // Sync drops shareB leaving only shareA: machine list stays mounted while shareA's pane is open.
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA], syncedCount: 0), .list)

        // Closing shareA's pane lets the deferred switch to the one-share home happen.
        homeSwitch.setHold(false, for: Self.shareA, inSingleHome: false)
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA], syncedCount: 0), .single(Self.shareA))
    }

    func testRemovedHeldShareDoesNotStickHome() {
        var homeSwitch = SharedMachineHomeSwitch()
        homeSwitch.setHold(true, for: Self.shareA, inSingleHome: true)

        // Share A itself was left elsewhere and removed by sync: home does not stay stuck on A.
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareB], syncedCount: 0), .single(Self.shareB))
    }

    // MARK: - #1410: pending folder navigation holds the one-share home until it settles

    func testPendingFolderNotificationHoldsSingleHomeUntilNavigationSettles() throws {
        var homeSwitch = SharedMachineHomeSwitch()
        var nav = GuestFolderNavigation()
        let api = GuestFolderMember(target: "t-api", name: "api")
        let workerAgent = try Self.agent(terminal: "t-worker", name: "worker")
        let route = GuestPushRoute(hostID: "host-1", guestID: "g-a", kind: .status,
                                   folderID: "f-1", target: "t-worker", agentName: "worker")

        // Member pane opens in one-share home, then sync adds shareB.
        nav.open(api)
        var showingPane = true
        homeSwitch.setHold(SharedMachineHomeSwitch.shareHoldsHome(showingPane: showingPane, folderNavigation: nav),
                           for: Self.shareA, inSingleHome: true)
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA, Self.shareB], syncedCount: 0), .single(Self.shareA))

        // Tapping a notification for another folder member closes the current pane and sets pendingRoute.
        nav.notificationTapped(route)
        showingPane = false
        let holdsDuringLoad = SharedMachineHomeSwitch.shareHoldsHome(showingPane: showingPane, folderNavigation: nav)
        XCTAssertTrue(holdsDuringLoad, "pending folder route must keep holding the one-share home")
        homeSwitch.setHold(holdsDuringLoad, for: Self.shareA, inSingleHome: true)
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA, Self.shareB], syncedCount: 0), .single(Self.shareA))

        // Roster lands with the notified member: pane reopens and home stays mounted.
        let askedFor = nav.pendingRoute
        if case .opened? = nav.rosterLanded([workerAgent], askedFor: askedFor, deleted: false) {
            showingPane = true
        } else {
            XCTFail("expected notified member to open")
        }
        let holdsAfterOpen = SharedMachineHomeSwitch.shareHoldsHome(showingPane: showingPane, folderNavigation: nav)
        XCTAssertTrue(holdsAfterOpen)
        homeSwitch.setHold(holdsAfterOpen, for: Self.shareA, inSingleHome: true)
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA, Self.shareB], syncedCount: 0), .single(Self.shareA))

        // Tapping a notification for a missing member settles on the list and releases the hold.
        let missingRoute = GuestPushRoute(hostID: "host-1", guestID: "g-a", kind: .status,
                                          folderID: "f-1", target: "t-gone", agentName: "gone")
        nav.notificationTapped(missingRoute)
        showingPane = false
        homeSwitch.setHold(SharedMachineHomeSwitch.shareHoldsHome(showingPane: showingPane, folderNavigation: nav),
                           for: Self.shareA, inSingleHome: true)
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA, Self.shareB], syncedCount: 0), .single(Self.shareA))

        let askedMissing = nav.pendingRoute
        if case .list? = nav.rosterLanded([workerAgent], askedFor: askedMissing, deleted: false) {
            showingPane = false
        } else {
            XCTFail("expected missing member to settle on list")
        }
        let holdsAfterSettle = SharedMachineHomeSwitch.shareHoldsHome(showingPane: showingPane, folderNavigation: nav)
        XCTAssertFalse(holdsAfterSettle)
        homeSwitch.setHold(holdsAfterSettle, for: Self.shareA, inSingleHome: true)
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA, Self.shareB], syncedCount: 0), .list)
    }

    // MARK: - #1411: closing one share's pane does not clear another share's protection

    func testClosingOneSharePaneDoesNotClearAnotherShareProtection() {
        // Trigger from review: B is open, notification opens A, B closes, sync drops B while A is open.
        var homeSwitch = SharedMachineHomeSwitch()
        homeSwitch.setHold(true, for: Self.shareB, inSingleHome: false)
        homeSwitch.setHold(true, for: Self.shareA, inSingleHome: false)
        homeSwitch.setHold(false, for: Self.shareB, inSingleHome: false)

        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA], syncedCount: 0), .list,
                       "closing shareB must not clear shareA's protection")

        homeSwitch.setHold(false, for: Self.shareA, inSingleHome: false)
        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA], syncedCount: 0), .single(Self.shareA))

        // Reverse open order: A opens first, B opens second, B closes while A is still open.
        homeSwitch.setHold(true, for: Self.shareA, inSingleHome: false)
        homeSwitch.setHold(true, for: Self.shareB, inSingleHome: false)
        homeSwitch.setHold(false, for: Self.shareB, inSingleHome: false)

        XCTAssertEqual(homeSwitch.home(peers: [Self.shareA], syncedCount: 0), .list,
                       "closing shareB must leave earlier-opened shareA protected")
    }
}
