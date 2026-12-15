import Foundation
import XCTest
@testable import HerdrKit

/// The roster publication path behind the 105-agent watchdog hang: a burst of live
/// events must reach the list as a bounded number of publications, end in exactly the
/// roster that publishing every event would have produced, and leave avatars and the
/// reorder animation alone when only statuses moved.
final class AgentRosterCoalescerTests: XCTestCase {
    private func agent(
        pane: String,
        status: String,
        name: String? = nil,
        completedUnixMs: Int64? = nil,
        avatar: [String: Any]? = nil
    ) throws -> AgentInfo {
        var object: [String: Any] = ["pane_id": pane, "agent_status": status, "agent": "codex"]
        if let name { object["name"] = name }
        if let completedUnixMs { object["last_completed_turn"] = ["completed_unix_ms": completedUnixMs] }
        if let avatar { object["avatar"] = avatar }
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(AgentInfo.self, from: data)
    }

    private func roster(count: Int) throws -> [AgentInfo] {
        try (0..<count).map { index in
            try agent(pane: String(format: "w1:p%03d", index), status: index < 60 ? "working" : "idle",
                      name: String(format: "agent-%03d", index))
        }
    }

    private func blocked(_ pane: String, seq: UInt64) throws -> AgentStatusStreamLine {
        try AgentStatusStreamLine.decode(
            #"{"seq":\#(seq),"event":"pane.agent_status_changed","data":{"pane_id":"\#(pane)","workspace_id":"w1","agent_status":"blocked","input_pending":true,"agent":"codex"}}"#
        )
    }

    // MARK: - Coalescer

    func testBurstOfLiveEventsPublishesOncePerWindowAndEndsInTheSequentialRoster() throws {
        let start = ContinuousClock.now
        let receivedAt = Date(timeIntervalSince1970: 1_800_000_000)
        var coalescer = AgentRosterCoalescer()
        var current = try roster(count: 105)
        var published: [AgentRosterCoalescer.Update] = []
        var flushDue: ContinuousClock.Instant?

        func publish(_ update: AgentRosterCoalescer.Update) {
            published.append(update)
            current = update.agents
        }

        // 50 status changes 20 ms apart: one second of events, the shape of the hang.
        for index in 0..<50 {
            let now = start + .milliseconds(20 * index)
            // The flush timer fires at its due time, between events.
            if let due = flushDue, due <= now {
                flushDue = nil
                if let update = coalescer.flush(at: due) { publish(update) }
            }
            let line = try blocked(String(format: "w1:p%03d", index), seq: UInt64(index + 1))
            // The app patches each event onto the newest roster, published or held.
            let base = coalescer.pending?.agents ?? current
            guard case .patch(let patched) = base.effect(of: line, receivedAt: receivedAt) else {
                return XCTFail("a listed pane's status change patches the roster")
            }
            switch coalescer.offer(.init(agents: patched, accounts: []), at: now) {
            case .publish(let update):
                publish(update)
            case .scheduleFlush(let delay):
                XCTAssertNil(flushDue, "one flush timer at a time")
                XCTAssertLessThanOrEqual(delay, AgentRosterCoalescer.defaultWindow)
                flushDue = now + delay
            case .coalesced:
                XCTAssertNotNil(flushDue, "a held roster always has a flush scheduled")
            }
        }
        if let due = flushDue, let update = coalescer.flush(at: due) { publish(update) }

        XCTAssertLessThanOrEqual(published.count, 6, "one second of events publishes about once per 250 ms window")
        XCTAssertGreaterThanOrEqual(published.count, 2, "the burst's first event and its trailing flush both publish")

        // Exactness: the final roster is the one sequential publication would have shown.
        var sequential = try roster(count: 105)
        for index in 0..<50 {
            let line = try blocked(String(format: "w1:p%03d", index), seq: UInt64(index + 1))
            guard case .patch(let patched) = sequential.effect(of: line, receivedAt: receivedAt) else {
                return XCTFail("sequential patch")
            }
            sequential = patched
        }
        XCTAssertEqual(current, sequential)
        XCTAssertNil(coalescer.pending)
    }

    func testFirstChangeAfterAQuietWindowPublishesAtOnce() throws {
        let start = ContinuousClock.now
        var coalescer = AgentRosterCoalescer()
        let first = AgentRosterCoalescer.Update(agents: try roster(count: 3), accounts: [])
        let second = AgentRosterCoalescer.Update(agents: try roster(count: 4), accounts: [])

        XCTAssertEqual(coalescer.offer(first, at: start), .publish(first))
        XCTAssertEqual(coalescer.offer(second, at: start + .milliseconds(300)), .publish(second))
        XCTAssertNil(coalescer.pending)
    }

    func testChangesInsideTheWindowAreHeldAndTheNewestFlushes() throws {
        let start = ContinuousClock.now
        var coalescer = AgentRosterCoalescer()
        let first = AgentRosterCoalescer.Update(agents: try roster(count: 3), accounts: [])
        let second = AgentRosterCoalescer.Update(agents: try roster(count: 4), accounts: [])
        let third = AgentRosterCoalescer.Update(agents: try roster(count: 5), accounts: [])

        XCTAssertEqual(coalescer.offer(first, at: start), .publish(first))
        XCTAssertEqual(coalescer.offer(second, at: start + .milliseconds(100)),
                       .scheduleFlush(after: .milliseconds(150)))
        XCTAssertEqual(coalescer.offer(third, at: start + .milliseconds(200)), .coalesced)
        XCTAssertEqual(coalescer.pending, third)

        XCTAssertEqual(coalescer.flush(at: start + .milliseconds(250)), third)
        XCTAssertNil(coalescer.flush(at: start + .milliseconds(260)), "a flush with nothing held is a no-op")
        // The flush restarted the window.
        XCTAssertEqual(coalescer.offer(first, at: start + .milliseconds(300)),
                       .scheduleFlush(after: .milliseconds(200)))
    }

    func testImmediatePublicationSupersedesTheHeldRoster() throws {
        let start = ContinuousClock.now
        var coalescer = AgentRosterCoalescer()
        let first = AgentRosterCoalescer.Update(agents: try roster(count: 3), accounts: [])
        let held = AgentRosterCoalescer.Update(agents: try roster(count: 4), accounts: [])
        let refreshed = AgentRosterCoalescer.Update(agents: try roster(count: 5), accounts: [])

        _ = coalescer.offer(first, at: start)
        _ = coalescer.offer(held, at: start + .milliseconds(10))
        XCTAssertEqual(coalescer.publishImmediately(refreshed, at: start + .milliseconds(20)), refreshed)
        XCTAssertNil(coalescer.pending)
        XCTAssertNil(coalescer.flush(at: start + .milliseconds(250)), "the superseded flush publishes nothing")
    }

    // MARK: - Reorder animation key

    func testRecencyReorderWithinAGroupKeepsTheGroupMembership() throws {
        let before = AgentRosterSnapshot(agents: [
            try agent(pane: "w1:p1", status: "idle", completedUnixMs: 1_000),
            try agent(pane: "w1:p2", status: "idle", completedUnixMs: 2_000),
        ])
        let after = AgentRosterSnapshot(agents: [
            try agent(pane: "w1:p1", status: "idle", completedUnixMs: 3_000),
            try agent(pane: "w1:p2", status: "idle", completedUnixMs: 2_000),
        ])

        XCTAssertNotEqual(before.agentList.rows.map(\.id), after.agentList.rows.map(\.id),
                          "precondition: a turn completing reorders the group")
        XCTAssertEqual(before.groupMembership, after.groupMembership)
    }

    func testMovingToAnotherGroupChangesTheGroupMembership() throws {
        let before = AgentRosterSnapshot(agents: [
            try agent(pane: "w1:p1", status: "working"),
            try agent(pane: "w1:p2", status: "idle"),
        ])
        let after = AgentRosterSnapshot(agents: [
            try agent(pane: "w1:p1", status: "blocked"),
            try agent(pane: "w1:p2", status: "idle"),
        ])
        let joined = AgentRosterSnapshot(agents: before.agents + [try agent(pane: "w1:p3", status: "idle")])

        XCTAssertNotEqual(before.groupMembership, after.groupMembership)
        XCTAssertNotEqual(before.groupMembership, joined.groupMembership)
    }

    // MARK: - Avatar index

    func testStatusOnlyChangeTouchesNoAvatar() throws {
        var index = AgentAvatarIndex()
        let mascot: [String: Any] = ["style": "mascot", "mascot": "bot"]
        let initial = index.update(agents: [
            try agent(pane: "w1:p1", status: "working", name: "a", avatar: mascot),
            try agent(pane: "w1:p2", status: "idle", name: "b"),
        ])
        XCTAssertEqual(initial.avatarKeys.count, 2, "every agent's avatar is new to an empty index")

        let statusOnly = index.update(agents: [
            try agent(pane: "w1:p1", status: "blocked", name: "a", avatar: mascot),
            try agent(pane: "w1:p2", status: "working", name: "b"),
        ])
        XCTAssertEqual(statusOnly, AgentAvatarIndex.Change(avatarKeys: [], sendersChanged: false))
    }

    func testAvatarChangeTouchesOnlyThatAgent() throws {
        var index = AgentAvatarIndex()
        let p1 = try agent(pane: "w1:p1", status: "working", name: "a")
        let p2 = try agent(pane: "w1:p2", status: "idle", name: "b")
        _ = index.update(agents: [p1, p2])

        let photo = try agent(pane: "w1:p2", status: "idle", name: "b",
                              avatar: ["style": "image", "sha256": String(repeating: "a", count: 64)])
        let change = index.update(agents: [p1, photo])
        XCTAssertEqual(change.avatarKeys, [photo.avatarKey])
        XCTAssertFalse(change.sendersChanged)
        XCTAssertEqual(index.reported[photo.avatarKey], .some(photo.avatar))

        let removed = index.update(agents: [p1])
        XCTAssertEqual(removed.avatarKeys, [photo.avatarKey])
        XCTAssertTrue(removed.sendersChanged)
        XCTAssertNil(index.reported[photo.avatarKey] as AgentAvatarDescriptor??)
    }

    func testRenameChangesSendersButNoAvatar() throws {
        var index = AgentAvatarIndex()
        _ = index.update(agents: [try agent(pane: "w1:p1", status: "working", name: "a")])
        let renamed = index.update(agents: [try agent(pane: "w1:p1", status: "working", name: "a2")])
        XCTAssertEqual(renamed, AgentAvatarIndex.Change(avatarKeys: [], sendersChanged: true))
    }
}
