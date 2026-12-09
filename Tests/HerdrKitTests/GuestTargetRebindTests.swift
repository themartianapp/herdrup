import Foundation
import XCTest
@testable import HerdrKit

final class GuestTargetRebindTests: XCTestCase {
    private let identity = GuestIdentity(privateKey: .init())

    private final class RecordedBindings: @unchecked Sendable {
        private let lock = NSLock()
        private var _values: [GuestAgentBinding] = []
        var values: [GuestAgentBinding] { lock.withLock { _values } }
        func append(_ value: GuestAgentBinding) { lock.withLock { _values.append(value) } }
    }

    private final class LockedShares: @unchecked Sendable {
        private let lock = NSLock()
        private var _shares: [GuestAccess]
        init(_ shares: [GuestAccess]) { _shares = shares }
        var shares: [GuestAccess] { lock.withLock { _shares } }
        @discardableResult
        func rebind(id: GuestAccess.ID, to binding: GuestAgentBinding) -> GuestAccess? {
            lock.withLock { GuestAccess.applyRebind(binding, forID: id, in: &_shares) }
        }
        func remove(id: GuestAccess.ID) {
            lock.withLock { _shares.removeAll { $0.id == id } }
        }
    }

    /// End-to-end returning guest handshake: host rebinds the grant to a new `terminal_id`
    /// AND renames the agent. `onAgentBinding` updates both the saved share and live
    /// `ContentCacheScope` before `agent.list` lands, so `isSharedAgent` matches immediately
    /// and the cache keeps the rebound+renamed agent and new terminal screen.
    func testReturningHandshakeRebindsTargetAndNameUpdatesStoreAndCacheAndMatchesSharedAgent() async throws {
        let host = FakeHost()
        let oldTarget = "term_660b000bf6726.9"
        let newTarget = "term_6622473518ae4.b"
        let initial = GuestAccess(
            guestID: "g_rebind",
            guestName: "plotarmordev",
            machineLabel: "Jerry's Mac Studio",
            ownerName: "Jerry",
            agentName: "old-agent",
            agentTarget: oldTarget,
            endpoint: host.endpoint,
            acceptedAt: Date(timeIntervalSince1970: 1_790_000_000),
            accountBound: true)

        host.reply = [
            "ok": true,
            "guest_id": "g_rebind",
            "agent": ["name": "renamed-agent", "target": newTarget],
        ]
        let listLine = #"{"id":"1","result":{"agents":[{"terminal_id":"\#(newTarget)","pane_id":"w1:p2","name":"renamed-agent","agent":"omp","agent_status":"idle","guest_running":true}]}}"#
        host.serve = { _ in [Data((listLine + "\n").utf8)] }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rebind-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ContentCache(root: dir)
        let scope = cache.scope(share: initial.id, sharedTarget: initial.agentTarget, sharedName: initial.agentName)
        let store = LockedShares([initial])
        let shareID = initial.id

        let transport = initial.transport(
            identity: identity,
            statements: StaticStatementSource(host: host.hostID),
            connector: host.connector(),
            onAgentBinding: { binding in
                scope.updateSharedAgent(target: binding.target, name: binding.name)
                store.rebind(id: shareID, to: binding)
            })
        let client = HerdrClient(transport: transport, contentCache: scope)

        let agents = try await client.agentList()
        cache.flush()

        let updated = try XCTUnwrap(store.shares.first)
        XCTAssertEqual(updated.agentTarget, newTarget)
        XCTAssertEqual(updated.agentName, "renamed-agent")
        XCTAssertEqual(updated.guestID, initial.guestID)
        XCTAssertEqual(updated.guestName, initial.guestName)
        XCTAssertEqual(updated.machineLabel, initial.machineLabel)
        XCTAssertEqual(updated.ownerName, initial.ownerName)
        XCTAssertEqual(updated.endpoint, initial.endpoint)
        XCTAssertEqual(updated.acceptedAt, initial.acceptedAt)
        XCTAssertEqual(updated.accountBound, initial.accountBound)

        // Persisted JSON round-trip preserves the rebound target and name.
        let persisted = try JSONDecoder().decode(GuestAccess.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(persisted, updated)

        // Matches immediately even when BOTH target AND name changed.
        let listed = try XCTUnwrap(agents.first)
        XCTAssertTrue(updated.isSharedAgent(listed))
        XCTAssertFalse(initial.isSharedAgent(listed))

        // Live ContentCacheScope now filters and stores for the rebound target only.
        XCTAssertEqual(scope.sharedTarget, newTarget)
        XCTAssertEqual(scope.sharedName, "renamed-agent")
        XCTAssertEqual(scope.agents()?.agents.map(\.terminalID), [newTarget])

        scope.storeTerminalText("rebound screen", pane: newTarget)
        scope.storeTerminalText("stale screen", pane: oldTarget)
        cache.flush()
        XCTAssertEqual(scope.terminalText(pane: newTarget), "rebound screen")
        XCTAssertNil(scope.terminalText(pane: oldTarget))
    }

    /// Rebinding a grant that was already removed from the store must never resurrect it or
    /// alter any unrelated remaining share.
    func testRebindNeverResurrectsRemovedShare() throws {
        let host = FakeHost()
        let removed = GuestAccess(
            guestID: "g_removed", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "alpha", agentTarget: "term_1",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let kept = GuestAccess(
            guestID: "g_kept", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "beta", agentTarget: "term_9",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 2))

        var shares = [kept]
        let result = GuestAccess.applyRebind(
            GuestAgentBinding(target: "term_2", name: "alpha-new"),
            forID: removed.id,
            in: &shares)

        XCTAssertNil(result)
        XCTAssertEqual(shares, [kept])
    }

    /// Stream handshakes (`pane.stream`), inherited `multi_request` reused sessions, and
    /// post-age-limit re-handshakes all deliver `GuestAgentBinding`.
    func testStreamAndReusedSessionDeliverReboundAgentBinding() async throws {
        let host = FakeHost()
        host.closeAfterServe = nil
        host.reply = [
            "ok": true,
            "guest_id": "g_reuse",
            "features": ["multi_request": true],
            "agent": ["name": "agent-v1", "target": "term_v1"],
        ]
        host.serve = { _ in [Data("{\"id\":\"1\",\"result\":{}}\n".utf8)] }
        let connector = host.connector(sessionAgeLimit: .milliseconds(200))

        let firstHeard = RecordedBindings()
        let first = RelayTransport(
            guestID: "g_reuse", endpoint: host.endpoint, identity: identity,
            connector: connector, onAgentBinding: { firstHeard.append($0) })
        _ = try await first.roundTrip(#"{"id":"1","method":"ping"}"#)
        XCTAssertEqual(firstHeard.values, [GuestAgentBinding(target: "term_v1", name: "agent-v1")])

        // Second transport inherits the open session and still hears its binding.
        let inheritedHeard = RecordedBindings()
        let second = RelayTransport(
            guestID: "g_reuse", endpoint: host.endpoint, identity: identity,
            connector: connector, onAgentBinding: { inheritedHeard.append($0) })
        _ = try await second.roundTrip(#"{"id":"2","method":"ping"}"#)
        XCTAssertEqual(host.hellos.count, 1, "reused existing session without extra handshake")
        XCTAssertEqual(inheritedHeard.values, [GuestAgentBinding(target: "term_v1", name: "agent-v1")])

        // Stream opens its own fresh handshake and immediately hears a new binding.
        host.reply = [
            "ok": true,
            "guest_id": "g_reuse",
            "features": ["multi_request": true],
            "agent": ["name": "agent-v2", "target": "term_v2"],
        ]
        let streamHeard = RecordedBindings()
        let streamTransport = RelayTransport(
            guestID: "g_reuse", endpoint: host.endpoint, identity: identity,
            connector: connector, onAgentBinding: { streamHeard.append($0) })
        for try await _ in streamTransport.stream(#"{"id":"s","method":"pane.stream"}"#) { break }
        XCTAssertEqual(streamHeard.values, [GuestAgentBinding(target: "term_v2", name: "agent-v2")])

        // Once the reused session ages out, roundTrip handshakes again and hears the new binding.
        let deadline = Date().addingTimeInterval(3)
        while firstHeard.values.last != GuestAgentBinding(target: "term_v2", name: "agent-v2"),
              Date() < deadline {
            _ = try await first.roundTrip(#"{"id":"poll","method":"ping"}"#)
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTAssertEqual(firstHeard.values.last, GuestAgentBinding(target: "term_v2", name: "agent-v2"))
    }

    /// Older hosts omitting `agent`, or malformed/empty/whitespace/control-char targets,
    /// never fire `onAgentBinding` and never clobber a valid saved `agentTarget` or `agentName`.
    func testInvalidOrMissingHelloAgentNeverClobbersSavedTargetOrName() async throws {
        let host = FakeHost()
        let saved = GuestAccess(
            guestID: "g_guard", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "good-name", agentTarget: "term_valid.1",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        host.serve = { _ in [Data("{\"ok\":true}\n".utf8)] }

        let invalidReplies: [[String: Any]] = [
            ["ok": true, "guest_id": "g_guard"],
            ["ok": true, "guest_id": "g_guard", "agent": NSNull()],
            ["ok": true, "guest_id": "g_guard", "agent": "not-an-object"],
            ["ok": true, "guest_id": "g_guard", "agent": ["name": "x"]],
            ["ok": true, "guest_id": "g_guard", "agent": ["name": "x", "target": ""]],
            ["ok": true, "guest_id": "g_guard", "agent": ["name": "x", "target": "   \t\n"]],
            ["ok": true, "guest_id": "g_guard", "agent": ["name": "x", "target": "term_1\ninjected"]],
            ["ok": true, "guest_id": "g_guard", "agent": ["name": "x", "target": "term 1"]],
            ["ok": true, "guest_id": "g_guard", "agent": ["name": "x", "target": "term_1\u{0000}"]],
            ["ok": true, "guest_id": "g_guard", "agent": ["name": "x", "target": 12345]],
            ["ok": true, "guest_id": "g_guard", "agent": ["name": "x", "target": String(repeating: "a", count: 257)]],
        ]

        let heard = RecordedBindings()
        let transport = saved.transport(
            identity: identity, connector: host.connector(),
            onAgentBinding: { heard.append($0) })

        for reply in invalidReplies {
            host.reply = reply
            _ = try await transport.roundTrip("ping")
        }
        XCTAssertTrue(heard.values.isEmpty, "invalid hello agent payloads must never emit a binding")

        // Direct GuestAccess.rebound / ContentCacheScope.updateSharedAgent also reject invalid targets.
        XCTAssertNil(saved.rebound(to: GuestAgentBinding(target: "", name: "other")))
        XCTAssertNil(saved.rebound(to: GuestAgentBinding(target: "  ", name: "other")))
        XCTAssertNil(saved.rebound(to: GuestAgentBinding(target: "term_1\n2", name: "other")))
        XCTAssertNil(saved.rebound(to: GuestAgentBinding(target: "term_valid.1", name: "good-name")),
                     "unchanged target and name returns nil")

        // Valid target with missing/blank/control-char name updates target while keeping saved name.
        let targetOnly = try XCTUnwrap(saved.rebound(to: GuestAgentBinding(target: "term_valid.2", name: "")))
        XCTAssertEqual(targetOnly.agentTarget, "term_valid.2")
        XCTAssertEqual(targetOnly.agentName, "good-name")

        let ctrlName = try XCTUnwrap(saved.rebound(to: GuestAgentBinding(target: "term_valid.2", name: "bad\u{0007}name")))
        XCTAssertEqual(ctrlName.agentTarget, "term_valid.2")
        XCTAssertEqual(ctrlName.agentName, "good-name")

        // ContentCacheScope ignores invalid targets and never clobbers a valid sharedTarget.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rebind-invalid-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let scope = ContentCache(root: dir).scope(share: saved.id, sharedTarget: saved.agentTarget, sharedName: saved.agentName)
        scope.updateSharedAgent(target: "", name: "nope")
        scope.updateSharedAgent(target: "   ", name: "nope")
        scope.updateSharedAgent(target: "term\n1", name: "nope")
        XCTAssertEqual(scope.sharedTarget, saved.agentTarget)
        XCTAssertEqual(scope.sharedName, saved.agentName)
    }

    /// A hello reply naming a different `guest_id` throws `.revoked` and never fires `onAgentBinding`.
    func testMismatchedGuestIDNeverFiresOnAgentBinding() async throws {
        let host = FakeHost()
        let access = GuestAccess(
            guestID: "g_expected", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "alpha", agentTarget: "term_1",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        host.reply = [
            "ok": true,
            "guest_id": "g_other",
            "agent": ["name": "other", "target": "term_other"],
        ]
        let heard = RecordedBindings()
        let transport = access.transport(
            identity: identity, connector: host.connector(),
            onAgentBinding: { heard.append($0) })

        do {
            _ = try await transport.roundTrip("ping")
            XCTFail("expected revoked error")
        } catch let error as GuestError {
            XCTAssertEqual(error, .revoked)
        }
        XCTAssertTrue(heard.values.isEmpty)
    }

    /// Accept / first-open hello reply parsing also rejects invalid targets (whitespace/control chars).
    func testAcceptRejectsInvalidTargetInHelloReply() throws {
        let host = FakeHost()
        let expected = GuestSession.ExpectedGrant(
            guestID: nil, guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "alpha")
        for badTarget in ["", "   ", "term_1\nfake", "term 1", "term_1\u{0000}"] {
            let reply: [String: Any] = [
                "ok": true,
                "guest_id": "g_1",
                "agent": ["name": "alpha", "target": badTarget],
            ]
            XCTAssertThrowsError(try GuestSession.access(
                from: reply, expecting: expected, endpoint: host.endpoint, now: Date(), accountBound: false))
        }
    }

    /// Seeded property/fuzz test over 300 boundary/randomized hello `agent` payloads.
    func testSeededPropertyFuzzHelloAgentBindingParser() {
        var rng = SplitMix64(seed: 0x5EED_2026_1209)
        let saved = GuestAccess(
            guestID: "g_fuzz", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "seed-agent", agentTarget: "term_seed.0",
            endpoint: FakeHost().endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let alphabet: [UnicodeScalar] = Array(
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:/% \t\n\r\u{0000}\u{0007}\u{001B}".unicodeScalars
        ) + [UnicodeScalar(0x00A0)!, UnicodeScalar(0x200B)!, UnicodeScalar(0x1F680)!]

        func randomString(maxLen: Int) -> String {
            let len = Int(rng.next() % UInt64(maxLen + 1))
            var scalars = String.UnicodeScalarView()
            scalars.reserveCapacity(len)
            for _ in 0..<len {
                scalars.append(alphabet[Int(rng.next() % UInt64(alphabet.count))])
            }
            return String(scalars)
        }

        for i in 0..<300 {
            let targetValue: Any
            switch i % 8 {
            case 0: targetValue = "term_\(String(rng.next(), radix: 16)).\(i % 16)"
            case 1: targetValue = ""
            case 2: targetValue = "   \t\r\n"
            case 3: targetValue = String(repeating: "x", count: 256 + (i % 5))
            case 4: targetValue = Int(i)
            case 5: targetValue = NSNull()
            case 6: targetValue = ["nested"]
            default: targetValue = randomString(maxLen: 40)
            }

            let nameValue: Any
            switch (i / 3) % 6 {
            case 0: nameValue = "agent-\(i)"
            case 1: nameValue = ""
            case 2: nameValue = "   "
            case 3: nameValue = String(repeating: "n", count: 128 + (i % 4))
            case 4: nameValue = NSNull()
            default: nameValue = randomString(maxLen: 32)
            }

            let reply: [String: Any] = [
                "ok": true,
                "guest_id": "g_fuzz",
                "agent": ["target": targetValue, "name": nameValue],
            ]

            if let binding = GuestAgentBinding(helloReply: reply) {
                XCTAssertFalse(binding.target.isEmpty)
                XCTAssertLessThanOrEqual(binding.target.count, GuestAgentBinding.maxTargetLength)
                XCTAssertFalse(binding.target.unicodeScalars.contains {
                    CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
                })
                if let name = binding.name {
                    XCTAssertFalse(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    XCTAssertLessThanOrEqual(name.count, GuestInvite.maxLabelLength)
                    XCTAssertFalse(name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
                }
                let effective = saved.effective(with: binding)
                XCTAssertEqual(effective.agentTarget, binding.target)
                XCTAssertEqual(effective.agentName, binding.name ?? saved.agentName)
                XCTAssertEqual(effective.guestID, saved.guestID)
                XCTAssertEqual(effective.endpoint, saved.endpoint)
            } else if let raw = targetValue as? String {
                let isValid = !raw.isEmpty && raw.count <= GuestAgentBinding.maxTargetLength
                    && !raw.unicodeScalars.contains {
                        CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
                    }
                XCTAssertFalse(isValid, "valid target \(raw.debugDescription) must not be rejected")
            }
        }
    }
}

private struct StaticStatementSource: GuestStatementSource {
    let host: String
    func statement(for host: String) async throws -> StatementCache.Statement {
        StatementCache.Statement(host: host, jws: "hdr.payload.sig", expires: Date().addingTimeInterval(600))
    }
}

private struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
