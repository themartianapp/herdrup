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
        func update(_ access: GuestAccess) {
            lock.withLock {
                guard let index = _shares.firstIndex(where: { $0.id == access.id }) else { return }
                _shares[index] = access
            }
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
            identity: identity, statements: nil, connector: host.connector(),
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
            identity: identity, statements: nil, connector: host.connector(),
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
                    XCTAssertFalse(DisplayLabel.containsControl(name))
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

    // MARK: - Hardening: stale reused.reply, late-hello, held-list, mixed-gram

    /// Stale pooled `reused.reply` must never roll back a newer binding observed by a stream
    /// (or another fresh handshake) and must drop the stale pooled session.
    func testReusedSessionNeverRollsBackNewerBindingObservedByStream() async throws {
        let host = FakeHost()
        host.closeAfterServe = nil
        host.reply = [
            "ok": true,
            "guest_id": "g_pool_rollback",
            "features": ["multi_request": true],
            "agent": ["name": "old-agent", "target": "term_old"],
        ]
        host.serve = { _ in [Data("{\"id\":\"1\",\"result\":{}}\n".utf8)] }
        let connector = host.connector(sessionAgeLimit: .seconds(120))

        let initial = GuestAccess(
            guestID: "g_pool_rollback", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "old-agent", agentTarget: "term_old",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rebind-pool-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ContentCache(root: dir)
        let scope = cache.scope(share: initial.id, sharedTarget: initial.agentTarget, sharedName: initial.agentName)
        let store = LockedShares([initial])
        let heard = RecordedBindings()
        let shareID = initial.id

        let transport = initial.transport(
            identity: identity, statements: nil, connector: connector,
            onAgentBinding: { binding in
                heard.append(binding)
                scope.updateSharedAgent(target: binding.target, name: binding.name)
                store.rebind(id: shareID, to: binding)
            })

        // 1. Warm the multi_request pooled session on term_old.
        _ = try await transport.roundTrip(#"{"id":"1","method":"ping"}"#)
        XCTAssertEqual(store.shares.first?.agentTarget, "term_old")
        XCTAssertEqual(host.hellos.count, 1)

        // 2. Host rebinds to term_new; a concurrent stream opens its own fresh handshake.
        host.reply = [
            "ok": true,
            "guest_id": "g_pool_rollback",
            "features": ["multi_request": true],
            "agent": ["name": "new-agent", "target": "term_new"],
        ]
        for try await _ in transport.stream(#"{"id":"s","method":"pane.stream"}"#) { break }
        XCTAssertEqual(store.shares.first?.agentTarget, "term_new")
        XCTAssertEqual(store.shares.first?.agentName, "new-agent")
        XCTAssertEqual(scope.sharedTarget, "term_new")

        // 3. Subsequent roundTrip MUST NOT replay stale reused.reply (term_old) or keep using S1.
        _ = try await transport.roundTrip(#"{"id":"2","method":"ping"}"#)
        XCTAssertEqual(store.shares.first?.agentTarget, "term_new",
                       "pooled reused.reply must not revert store back to term_old")
        XCTAssertEqual(store.shares.first?.agentName, "new-agent")
        XCTAssertEqual(scope.sharedTarget, "term_new",
                       "pooled reused.reply must not revert ContentCacheScope back to term_old")
        XCTAssertEqual(scope.sharedName, "new-agent")
        XCTAssertEqual(heard.values.last, GuestAgentBinding(target: "term_new", name: "new-agent"))
        XCTAssertTrue(connector.sockets[0].closed, "stale pooled session must be closed after rebind")
    }

    /// Overlapping returning Noise handshakes for the same grant must not complete out of
    /// order (`late-hello`) and roll back a newer `term_new` binding to `term_old`.
    func testConcurrentHandshakesNeverRollBackNewerRebindOutOfOrder() async throws {
        let host = FakeHost()
        host.serve = { _ in [Data("{\"id\":\"1\",\"result\":{}}\n".utf8)] }
        let baseConnector = host.connector()
        let gate = HandshakeGateConnector(base: baseConnector, holdHandshakeIndex: 1)

        let initial = GuestAccess(
            guestID: "g_late_hello", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "old-agent", agentTarget: "term_old",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rebind-late-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ContentCache(root: dir)
        let scope = cache.scope(share: initial.id, sharedTarget: initial.agentTarget, sharedName: initial.agentName)
        let store = LockedShares([initial])
        let heard = RecordedBindings()
        let shareID = initial.id

        let transport = initial.transport(
            identity: identity, statements: nil, connector: gate,
            onAgentBinding: { binding in
                heard.append(binding)
                scope.updateSharedAgent(target: binding.target, name: binding.name)
                store.rebind(id: shareID, to: binding)
            })

        // 1. Handshake #1 starts while host is on term_old; its message-2 is held in flight.
        host.reply = [
            "ok": true,
            "guest_id": "g_late_hello",
            "agent": ["name": "old-agent", "target": "term_old"],
        ]
        let firstCall = Task { try await transport.roundTrip(#"{"id":"1","method":"ping"}"#) }
        try await gate.waitUntilHeld()

        // 2. Host rebinds to term_new while handshake #1 is still in flight; handshake #2 starts.
        host.reply = [
            "ok": true,
            "guest_id": "g_late_hello",
            "agent": ["name": "new-agent", "target": "term_new"],
        ]
        let secondCall = Task {
            for try await _ in transport.stream(#"{"id":"s","method":"pane.stream"}"#) { break }
        }
        // Give an unserialized transport plenty of time to race handshake #2 ahead of #1.
        try await Task.sleep(nanoseconds: 150_000_000)

        // 3. Release handshake #1's delayed message-2 and await both calls.
        gate.releaseHeld()
        _ = try await firstCall.value
        try await secondCall.value

        XCTAssertEqual(store.shares.first?.agentTarget, "term_new",
                       "delayed older hello must not roll back term_new to term_old")
        XCTAssertEqual(store.shares.first?.agentName, "new-agent")
        XCTAssertEqual(scope.sharedTarget, "term_new")
        XCTAssertEqual(heard.values.last, GuestAgentBinding(target: "term_new", name: "new-agent"))
        if let newIndex = heard.values.firstIndex(where: { $0.target == "term_new" }) {
            XCTAssertFalse(
                heard.values[newIndex...].contains(where: { $0.target == "term_old" }),
                "term_old must never be emitted after term_new: \(heard.values)")
        } else {
            XCTFail("expected term_new binding to be observed")
        }
    }

    /// Mixed-gram guard: a stale `AgentInfo` from `term_old` must never supply its old name
    /// when `GuestAccess` has rebound to `term_new`.
    func testLiveAgentNameIgnoresStaleListedAgentFromPreviousTarget() throws {
        let rebound = GuestAccess(
            guestID: "g_mix", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "new-agent", agentTarget: "term_new",
            endpoint: FakeHost().endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let staleListed = try JSONDecoder().decode(
            AgentInfo.self,
            from: Data(#"{"terminal_id":"term_old","pane_id":"w1:p1","name":"old-agent"}"#.utf8))
        XCTAssertEqual(rebound.liveAgentName(listed: staleListed), "new-agent",
                       "stale listed agent for term_old must not override rebound agentName")
    }

    /// Case B (`held-list`): an in-flight `agent.list` on `term_old` overtaken by a
    /// concurrent rebind to `term_new` retries once on the new binding instead of matching
    /// `shared == nil` and falsely reporting `.paused` / "Agent unavailable".
    func testInFlightAgentListOvertakenByConcurrentRebindDoesNotReportPaused() async throws {
        let host = FakeHost()
        host.closeAfterServe = nil
        host.reply = [
            "ok": true,
            "guest_id": "g_held_list",
            "features": ["multi_request": true],
            "agent": ["name": "old-agent", "target": "term_old"],
        ]
        let listLock = NSLock()
        var listCalls = 0
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            if line.contains("\"agent.list\"") {
                let call = listLock.withLock { () -> Int in listCalls += 1; return listCalls }
                let body = call == 1
                    ? #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"term_old","pane_id":"w1:p1","name":"old-agent","agent":"omp","agent_status":"idle","guest_running":true}]}}"#
                    : #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"term_new","pane_id":"w1:p2","name":"new-agent","agent":"omp","agent_status":"idle","guest_running":true}]}}"#
                return [Data((body + "\n").utf8)]
            }
            return [Data(#"{"id":"\#(id)","result":{}}"#.utf8 + [0x0a])]
        }
        let connector = host.connector()
        let initial = GuestAccess(
            guestID: "g_held_list", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "old-agent", agentTarget: "term_old",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let store = LockedShares([initial])
        let bindingState = GuestAgentBindingState()
        let shareID = initial.id

        let transport = initial.transport(
            identity: identity, statements: nil, connector: connector,
            onAgentBinding: { binding in
                bindingState.record(binding)
                store.rebind(id: shareID, to: binding)
            })
        let client = HerdrClient(transport: transport)

        // 1. Warm the pooled session on term_old.
        _ = try await transport.roundTrip(#"{"id":"warm","method":"ping"}"#)
        XCTAssertEqual(bindingState.revision, 1)

        // 2. Hold the first agent.list response (which will answer with term_old).
        var heldOnce = false
        host.holdReply = { line in
            guard line.contains("\"agent.list\""), !heldOnce else { return false }
            heldOnce = true
            return true
        }
        let resolveTask = Task {
            try await GuestAccess.fetchSharedAgentListing(
                client: client,
                bindingState: bindingState,
                currentAccess: { store.shares.first ?? initial },
                onBindingObserved: { binding, rev in
                guard bindingState.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        }
        let deadline = Date().addingTimeInterval(2)
        while !host.requests.contains(where: { $0.contains("\"agent.list\"") }), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // 3. While agent.list is in flight on term_old, host rebinds to term_new and a stream learns it.
        host.reply = [
            "ok": true,
            "guest_id": "g_held_list",
            "features": ["multi_request": true],
            "agent": ["name": "new-agent", "target": "term_new"],
        ]
        for try await _ in transport.stream(#"{"id":"s","method":"pane.stream"}"#) { break }
        XCTAssertEqual(store.shares.first?.agentTarget, "term_new")
        XCTAssertEqual(bindingState.revision, 2)

        // 4. Release the overtaken agent.list (carrying term_old); fetchSharedAgentListing
        // detects the revision change, retries once on the fresh binding, and resolves term_new.
        try host.release()
        let outcome = try await resolveTask.value
        guard case .resolved(let current, _, let shared, let rev) = outcome else {
            return XCTFail("expected resolved listing, got \(outcome)")
        }
        XCTAssertEqual(current.agentTarget, "term_new")
        XCTAssertEqual(current.agentName, "new-agent")
        XCTAssertEqual(shared?.terminalID, "term_new",
                       "overtaken agent.list must retry and resolve term_new instead of reporting paused")
        XCTAssertEqual(rev, 2)
        XCTAssertEqual(listLock.withLock { listCalls }, 2, "retried once on the rebound target")
    }

    /// Case A: when `agent.list` itself triggers a rebind to `term_new` AND `term_new` is
    /// genuinely paused (absent from the host's list), the single retry confirms stable
    /// revision and returns `.resolved(..., shared: nil)`.
    func testSelfRebindToGenuinelyPausedTargetStillReportsPaused() async throws {
        let host = FakeHost()
        host.reply = [
            "ok": true,
            "guest_id": "g_case_a",
            "agent": ["name": "recreated", "target": "term_new"],
        ]
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            return [Data(#"{"id":"\#(id)","result":{"agents":[]}}"#.utf8 + [0x0a])]
        }
        let initial = GuestAccess(
            guestID: "g_case_a", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "old", agentTarget: "term_old",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let store = LockedShares([initial])
        let bindingState = GuestAgentBindingState()
        let shareID = initial.id
        let transport = initial.transport(
            identity: identity, statements: nil, connector: host.connector(),
            onAgentBinding: { binding in
                bindingState.record(binding)
                store.rebind(id: shareID, to: binding)
            })
        let client = HerdrClient(transport: transport)

        let outcome = try await GuestAccess.fetchSharedAgentListing(
            client: client,
            bindingState: bindingState,
            currentAccess: { store.shares.first ?? initial },
            onBindingObserved: { binding, rev in
                guard bindingState.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })

        guard case .resolved(let current, let agents, let shared, let rev) = outcome else {
            return XCTFail("expected resolved listing for genuinely paused target, got \(outcome)")
        }
        XCTAssertEqual(current.agentTarget, "term_new")
        XCTAssertTrue(agents.isEmpty)
        XCTAssertNil(shared, "genuinely paused rebound target must still resolve shared == nil")
        XCTAssertEqual(rev, 1)
    }

    /// Case B2: even when the rebound target keeps the SAME agent name (`alpha`), an overtaken
    /// `term_old` row with `guest_running: false` must never falsely match `term_new` by name.
    func testSameNameRebindNeverMatchesStaleOldTerminalByName() async throws {
        let host = FakeHost()
        host.closeAfterServe = nil
        host.reply = [
            "ok": true,
            "guest_id": "g_same_name",
            "features": ["multi_request": true],
            "agent": ["name": "alpha", "target": "term_old"],
        ]
        let listLock = NSLock()
        var listCalls = 0
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            if line.contains("\"agent.list\"") {
                let call = listLock.withLock { () -> Int in listCalls += 1; return listCalls }
                let body = call == 1
                    ? #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"term_old","pane_id":"w1:p1","name":"alpha","agent":"omp","agent_status":"idle","guest_running":false}]}}"#
                    : #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"term_new","pane_id":"w1:p2","name":"alpha","agent":"omp","agent_status":"idle","guest_running":true}]}}"#
                return [Data((body + "\n").utf8)]
            }
            return [Data(#"{"id":"\#(id)","result":{}}"#.utf8 + [0x0a])]
        }
        let initial = GuestAccess(
            guestID: "g_same_name", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "alpha", agentTarget: "term_old",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let store = LockedShares([initial])
        let bindingState = GuestAgentBindingState()
        let shareID = initial.id
        let transport = initial.transport(
            identity: identity, statements: nil, connector: host.connector(),
            onAgentBinding: { binding in
                bindingState.record(binding)
                store.rebind(id: shareID, to: binding)
            })
        let client = HerdrClient(transport: transport)

        _ = try await transport.roundTrip(#"{"id":"warm","method":"ping"}"#)

        var heldOnce = false
        host.holdReply = { line in
            guard line.contains("\"agent.list\""), !heldOnce else { return false }
            heldOnce = true
            return true
        }
        let resolveTask = Task {
            try await GuestAccess.fetchSharedAgentListing(
                client: client,
                bindingState: bindingState,
                currentAccess: { store.shares.first ?? initial },
                onBindingObserved: { binding, rev in
                guard bindingState.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        }
        let deadline = Date().addingTimeInterval(2)
        while !host.requests.contains(where: { $0.contains("\"agent.list\"") }), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        host.reply = [
            "ok": true,
            "guest_id": "g_same_name",
            "features": ["multi_request": true],
            "agent": ["name": "alpha", "target": "term_new"],
        ]
        for try await _ in transport.stream(#"{"id":"s","method":"pane.stream"}"#) { break }
        try host.release()

        let outcome = try await resolveTask.value
        guard case .resolved(_, _, let shared, _) = outcome else {
            return XCTFail("expected resolved listing, got \(outcome)")
        }
        XCTAssertEqual(shared?.terminalID, "term_new")
        XCTAssertEqual(shared?.guestRunning, true)
    }

    /// Handshake serialization must still honour `withDeadline` / cancellation cleanly without
    /// deadlocking subsequent handshakes for the same grant.
    func testHandshakeGateSupportsDeadlineCancellationWithoutDeadlock() async throws {
        let host = FakeHost()
        host.reply = [
            "ok": true,
            "guest_id": "g_cancel_gate",
            "agent": ["name": "alpha", "target": "term_1"],
        ]
        host.serve = { _ in [Data("{\"id\":\"1\",\"result\":{}}\n".utf8)] }
        let baseConnector = host.connector()
        let holderGate = HandshakeGateConnector(base: baseConnector, holdHandshakeIndex: 1, roundTripLimit: .seconds(5))
        let waiterConnector = CustomLimitConnector(base: baseConnector, roundTripLimit: .milliseconds(250))

        let holderTransport = RelayTransport(
            guestID: "g_cancel_gate", endpoint: host.endpoint, identity: identity, connector: holderGate)
        let waiterTransport = RelayTransport(
            guestID: "g_cancel_gate", endpoint: host.endpoint, identity: identity, connector: waiterConnector)

        // 1. Stream holds the handshake gate while waiting for message-2 (with a longer limit
        // than the waiting roundTrip so the waiter's own deadline fires first).
        let streamTask = Task {
            for try await _ in holderTransport.stream(#"{"id":"s","method":"pane.stream"}"#) { break }
        }
        try await holderGate.waitUntilHeld()

        // 2. A roundTrip waiting behind the held handshake times out cleanly via `withDeadline`.
        do {
            _ = try await waiterTransport.roundTrip(#"{"id":"timed","method":"ping"}"#)
            XCTFail("expected requestTimedOut while waiting on held handshake gate")
        } catch TransportError.requestTimedOut {
        }

        // 3. Cancelling the stalled stream closes its opening socket and releases the gate so
        // a later call succeeds immediately without deadlock.
        streamTask.cancel()
        holderGate.releaseHeld()
        _ = try? await streamTask.value

        let reply = try await waiterTransport.roundTrip(#"{"id":"after","method":"ping"}"#)
        XCTAssertEqual(reply, #"{"id":"1","result":{}}"#)
    }

    /// `GuestAgentBindingState.noteListedRename` updates the tracked name at the matching
    /// revision without bumping revision, and refuses to clobber a newer rebind revision.
    func testBindingStateNoteListedRenameRespectsRevision() {
        let state = GuestAgentBindingState()
        let first = state.record(GuestAgentBinding(target: "term_1", name: "alpha"))
        XCTAssertTrue(first.changed)
        XCTAssertEqual(first.snapshot.revision, 1)

        // Duplicate record does not bump revision.
        let dup = state.record(GuestAgentBinding(target: "term_1", name: "alpha"))
        XCTAssertFalse(dup.changed)
        XCTAssertEqual(dup.snapshot.revision, 1)

        // Listed rename at matching revision updates name without bumping revision.
        state.noteListedRename(target: "term_1", name: "beta", at: 1)
        XCTAssertEqual(state.latest, GuestAgentBinding(target: "term_1", name: "beta"))
        XCTAssertEqual(state.revision, 1)

        // Newer rebind bumps revision to 2; stale revision-1 listed rename is ignored.
        let second = state.record(GuestAgentBinding(target: "term_2", name: "gamma"))
        XCTAssertTrue(second.changed)
        XCTAssertEqual(second.snapshot.revision, 2)

        state.noteListedRename(target: "term_2", name: "stale-name", at: 1)
        XCTAssertEqual(state.latest, GuestAgentBinding(target: "term_2", name: "gamma"))
    }

    /// If concurrent handshakes rebind the grant during BOTH the initial `agent.list` and its
    /// immediate retry, `fetchSharedAgentListing` returns `.superseded` instead of falsely
    /// resolving `shared == nil` (`.paused`).
    func testDoubleRebindDuringRetryReturnsSuperseded() async throws {
        let host = FakeHost()
        host.closeAfterServe = nil
        host.reply = [
            "ok": true,
            "guest_id": "g_double_rebind",
            "features": ["multi_request": true],
            "agent": ["name": "agent-1", "target": "term_1"],
        ]
        let listLock = NSLock()
        var listCalls = 0
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            if line.contains("\"agent.list\"") {
                let call = listLock.withLock { () -> Int in listCalls += 1; return listCalls }
                let body = call == 1
                    ? #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"term_1","pane_id":"w1:p1","name":"agent-1","guest_running":true}]}}"#
                    : #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"term_2","pane_id":"w1:p2","name":"agent-2","guest_running":true}]}}"#
                return [Data((body + "\n").utf8)]
            }
            return [Data(#"{"id":"\#(id)","result":{}}"#.utf8 + [0x0a])]
        }
        let initial = GuestAccess(
            guestID: "g_double_rebind", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "agent-1", agentTarget: "term_1",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let store = LockedShares([initial])
        let bindingState = GuestAgentBindingState()
        let shareID = initial.id
        let transport = initial.transport(
            identity: identity, statements: nil, connector: host.connector(),
            onAgentBinding: { binding in
                bindingState.record(binding)
                store.rebind(id: shareID, to: binding)
            })
        let client = HerdrClient(transport: transport)

        _ = try await transport.roundTrip(#"{"id":"warm","method":"ping"}"#)

        // Hold EVERY agent.list call so we can rebind concurrently during both attempt 0 and 1.
        host.holdReply = { $0.contains("\"agent.list\"") }
        let resolveTask = Task {
            try await GuestAccess.fetchSharedAgentListing(
                client: client,
                bindingState: bindingState,
                currentAccess: { store.shares.first ?? initial },
                onBindingObserved: { binding, rev in
                guard bindingState.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        }

        func waitForListCount(_ expected: Int) async throws {
            let deadline = Date().addingTimeInterval(2)
            while host.requests.filter({ $0.contains("\"agent.list\"") }).count < expected,
                  Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }

        // Attempt 0 in flight on term_1 -> concurrent rebind to term_2.
        try await waitForListCount(1)
        host.reply = [
            "ok": true,
            "guest_id": "g_double_rebind",
            "features": ["multi_request": true],
            "agent": ["name": "agent-2", "target": "term_2"],
        ]
        for try await _ in transport.stream(#"{"id":"s1","method":"pane.stream"}"#) { break }
        try host.release()

        // Attempt 1 (retry) in flight on term_2 -> concurrent rebind to term_3.
        try await waitForListCount(2)
        host.reply = [
            "ok": true,
            "guest_id": "g_double_rebind",
            "features": ["multi_request": true],
            "agent": ["name": "agent-3", "target": "term_3"],
        ]
        for try await _ in transport.stream(#"{"id":"s2","method":"pane.stream"}"#) { break }
        try host.release()

        let outcome = try await resolveTask.value
        guard case .superseded(let current, let rev) = outcome else {
            return XCTFail("expected .superseded when retry is also overtaken, got \(outcome)")
        }
        XCTAssertEqual(current.agentTarget, "term_3")
        XCTAssertEqual(current.agentName, "agent-3")
        XCTAssertEqual(rev, 3)
    }

    // MARK: - Live rebind on reused multi_request session

    /// When herdr rebinds a grant live (`term_old` -> `term_new`) while a `multi_request`
    /// session is already open, herdr reloads the grant before every request on the reused
    /// socket without a new returning Noise handshake. `fetchSharedAgentListing` sees a
    /// non-empty list contradicting the cached target (`revAfter == revBefore`), drops the
    /// reused session, confirms once over a fresh Noise handshake, observes `term_new`, and
    /// resolves `shared.terminalID == "term_new"` with zero false `.paused`.
    func testLiveRebindOnReusedSessionDropsPoolAndResolvesNewTargetWithoutFalsePaused() async throws {
        let host = FakeHost()
        host.closeAfterServe = nil
        host.reply = [
            "ok": true,
            "guest_id": "g_live_rebind",
            "features": ["multi_request": true],
            "agent": ["name": "old-agent", "target": "term_old"],
        ]
        let listLock = NSLock()
        var currentListedTarget = "term_old"
        var currentListedName = "old-agent"
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            let (target, name) = listLock.withLock { (currentListedTarget, currentListedName) }
            let body = #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"\#(target)","pane_id":"w1:p1","name":"\#(name)","agent":"omp","agent_status":"idle","guest_running":true}]}}"#
            return [Data((body + "\n").utf8)]
        }

        let connector = host.connector(sessionAgeLimit: .seconds(120))
        let initial = GuestAccess(
            guestID: "g_live_rebind", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "old-agent", agentTarget: "term_old",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rebind-live-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ContentCache(root: dir)
        let scope = cache.scope(share: initial.id, sharedTarget: initial.agentTarget, sharedName: initial.agentName)
        let store = LockedShares([initial])
        let bindingState = GuestAgentBindingState()
        let shareID = initial.id

        let transport = initial.transport(
            identity: identity, statements: nil, connector: connector,
            onAgentBinding: { binding in
                bindingState.record(binding)
                scope.updateSharedAgent(target: binding.target, name: binding.name)
                store.rebind(id: shareID, to: binding)
            })
        let client = HerdrClient(transport: transport, contentCache: scope)

        // 1. First fetch opens the reusable multi_request session on term_old and returns [term_old].
        let firstOutcome = try await GuestAccess.fetchSharedAgentListing(
            client: client,
            bindingState: bindingState,
            currentAccess: { store.shares.first ?? initial },
            onBindingObserved: { binding, rev in
                guard bindingState.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        guard case .resolved(let firstAccess, _, let firstShared, let firstRev) = firstOutcome else {
            return XCTFail("expected resolved listing on initial fetch, got \(firstOutcome)")
        }
        XCTAssertEqual(firstAccess.agentTarget, "term_old")
        XCTAssertEqual(firstShared?.terminalID, "term_old")
        XCTAssertEqual(firstRev, 1)
        XCTAssertEqual(host.hellos.count, 1)
        XCTAssertFalse(connector.sockets[0].closed, "reusable session should stay parked between polls")

        // 2. Host rebinds live to term_new WITHOUT closing the open multi_request socket:
        // requests on the reused socket now return [term_new], and a fresh handshake reports term_new.
        listLock.withLock {
            currentListedTarget = "term_new"
            currentListedName = "new-agent"
        }
        host.reply = [
            "ok": true,
            "guest_id": "g_live_rebind",
            "features": ["multi_request": true],
            "agent": ["name": "new-agent", "target": "term_new"],
        ]

        // 3. Second fetch hits the reused socket first, sees [term_new] contradicting term_old,
        // drops the reused session, handshakes afresh, observes term_new, and resolves cleanly.
        let secondOutcome = try await GuestAccess.fetchSharedAgentListing(
            client: client,
            bindingState: bindingState,
            currentAccess: { store.shares.first ?? initial },
            onBindingObserved: { binding, rev in
                guard bindingState.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        guard case .resolved(let secondAccess, _, let secondShared, let secondRev) = secondOutcome else {
            return XCTFail("expected resolved listing after live rebind, got \(secondOutcome)")
        }
        XCTAssertEqual(secondAccess.agentTarget, "term_new")
        XCTAssertEqual(secondAccess.agentName, "new-agent")
        XCTAssertEqual(secondShared?.terminalID, "term_new",
                       "live rebind on reused session must drop pool and resolve term_new instead of returning nil")
        XCTAssertEqual(secondRev, 2)
        XCTAssertEqual(host.hellos.count, 2, "must perform one fresh handshake to learn term_new")
        XCTAssertTrue(connector.sockets[0].closed, "stale reused session must be closed")
        XCTAssertEqual(store.shares.first?.agentTarget, "term_new")
        XCTAssertEqual(store.shares.first?.agentName, "new-agent")
        XCTAssertEqual(scope.sharedTarget, "term_new")
        XCTAssertEqual(scope.sharedName, "new-agent")
        cache.flush()
        XCTAssertEqual(scope.agents()?.agents.map(\.terminalID), ["term_new"])

        // 4. Subsequent poll reuses the newly opened term_new session without extra handshakes.
        let thirdOutcome = try await GuestAccess.fetchSharedAgentListing(
            client: client,
            bindingState: bindingState,
            currentAccess: { store.shares.first ?? initial },
            onBindingObserved: { binding, rev in
                guard bindingState.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        guard case .resolved(_, _, let thirdShared, _) = thirdOutcome else {
            return XCTFail("expected resolved listing on steady-state poll, got \(thirdOutcome)")
        }
        XCTAssertEqual(thirdShared?.terminalID, "term_new")
        XCTAssertEqual(host.hellos.count, 2, "steady-state poll reuses the fresh term_new session")
    }

    /// A genuinely empty `agent.list` (`[]`) when `revAfter == revBefore` must NOT drop the
    /// reused session or trigger a pointless fresh-session reconnect.
    func testEmptyAgentListOnReusedSessionDoesNotDropPoolOrReconnect() async throws {
        let host = FakeHost()
        host.closeAfterServe = nil
        host.reply = [
            "ok": true,
            "guest_id": "g_empty_reuse",
            "features": ["multi_request": true],
            "agent": ["name": "alpha", "target": "term_old"],
        ]
        let stateLock = NSLock()
        var returnEmpty = false
        var listCalls = 0
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            let empty = stateLock.withLock { () -> Bool in
                listCalls += 1
                return returnEmpty
            }
            let body = empty
                ? #"{"id":"\#(id)","result":{"agents":[]}}"#
                : #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"term_old","pane_id":"w1:p1","name":"alpha","agent":"omp","agent_status":"idle","guest_running":true}]}}"#
            return [Data((body + "\n").utf8)]
        }

        let connector = host.connector(sessionAgeLimit: .seconds(120))
        let initial = GuestAccess(
            guestID: "g_empty_reuse", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "alpha", agentTarget: "term_old",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let store = LockedShares([initial])
        let bindingState = GuestAgentBindingState()
        let shareID = initial.id

        let transport = initial.transport(
            identity: identity, statements: nil, connector: connector,
            onAgentBinding: { binding in
                bindingState.record(binding)
                store.rebind(id: shareID, to: binding)
            })
        let client = HerdrClient(transport: transport)

        // 1. Warm the pooled session on term_old.
        let warm = try await GuestAccess.fetchSharedAgentListing(
            client: client,
            bindingState: bindingState,
            currentAccess: { store.shares.first ?? initial },
            onBindingObserved: { binding, rev in
                guard bindingState.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        guard case .resolved(_, _, let warmShared, _) = warm else {
            return XCTFail("expected warm listing, got \(warm)")
        }
        XCTAssertEqual(warmShared?.terminalID, "term_old")
        XCTAssertEqual(host.hellos.count, 1)

        // 2. Host genuinely pauses / removes the agent so agent.list returns [].
        stateLock.withLock { returnEmpty = true }
        let paused = try await GuestAccess.fetchSharedAgentListing(
            client: client,
            bindingState: bindingState,
            currentAccess: { store.shares.first ?? initial },
            onBindingObserved: { binding, rev in
                guard bindingState.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        guard case .resolved(let current, let agents, let shared, let rev) = paused else {
            return XCTFail("expected resolved paused listing, got \(paused)")
        }
        XCTAssertEqual(current.agentTarget, "term_old")
        XCTAssertTrue(agents.isEmpty)
        XCTAssertNil(shared)
        XCTAssertEqual(rev, 1)
        XCTAssertEqual(host.hellos.count, 1, "genuinely empty list must not reconnect")
        XCTAssertFalse(connector.sockets[0].closed, "reused session must stay open on genuinely empty list")
        XCTAssertEqual(stateLock.withLock { listCalls }, 2, "no retry on genuinely empty list")
    }

    /// Even if a fresh handshake still disagrees with a non-empty `agent.list`, confirmation
    /// is strictly bounded to one fresh-admission retry and resolves `shared == nil` cleanly.
    func testPersistentMismatchedNonEmptyListIsBoundedToSingleFreshRetry() async throws {
        let host = FakeHost()
        host.closeAfterServe = nil
        host.reply = [
            "ok": true,
            "guest_id": "g_bounded_retry",
            "features": ["multi_request": true],
            "agent": ["name": "alpha", "target": "term_old"],
        ]
        let listLock = NSLock()
        var listCalls = 0
        var mismatch = false
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            let shouldMismatch = listLock.withLock { () -> Bool in
                listCalls += 1
                return mismatch
            }
            let target = shouldMismatch ? "term_unrelated" : "term_old"
            let name = shouldMismatch ? "other" : "alpha"
            let body = #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"\#(target)","pane_id":"w1:p1","name":"\#(name)","agent":"omp","agent_status":"idle","guest_running":true}]}}"#
            return [Data((body + "\n").utf8)]
        }

        let connector = host.connector(sessionAgeLimit: .seconds(120))
        let initial = GuestAccess(
            guestID: "g_bounded_retry", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "alpha", agentTarget: "term_old",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let store = LockedShares([initial])
        let bindingState = GuestAgentBindingState()
        let shareID = initial.id

        let transport = initial.transport(
            identity: identity, statements: nil, connector: connector,
            onAgentBinding: { binding in
                bindingState.record(binding)
                store.rebind(id: shareID, to: binding)
            })
        let client = HerdrClient(transport: transport)

        _ = try await GuestAccess.fetchSharedAgentListing(
            client: client,
            bindingState: bindingState,
            currentAccess: { store.shares.first ?? initial },
            onBindingObserved: { binding, rev in
                guard bindingState.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        XCTAssertEqual(host.hellos.count, 1)

        // List contradicts hello even after a fresh handshake.
        listLock.withLock { mismatch = true }
        let outcome = try await GuestAccess.fetchSharedAgentListing(
            client: client,
            bindingState: bindingState,
            currentAccess: { store.shares.first ?? initial },
            onBindingObserved: { binding, rev in
                guard bindingState.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        guard case .resolved(let current, let agents, let shared, let rev) = outcome else {
            return XCTFail("expected resolved listing after bounded retry, got \(outcome)")
        }
        XCTAssertEqual(current.agentTarget, "term_old")
        XCTAssertEqual(agents.map(\.terminalID), ["term_unrelated"])
        XCTAssertNil(shared)
        XCTAssertEqual(rev, 1)
        XCTAssertEqual(host.hellos.count, 2, "must attempt exactly one fresh handshake")
        XCTAssertEqual(listLock.withLock { listCalls }, 3, "1 warm + 1 reused mismatch + 1 fresh confirmation")
    }

    /// A fresh client sharing the grant's `ReusableSession` that inherits a stale parked
    /// `term_old` session right after a live host rebind to `term_new` (so its own
    /// `bindingState` advances 0 -> 1 with `term_old` on attempt 0) still drops the stale
    /// reused session and resolves `term_new` on the bounded fresh retry.
    func testFreshClientInheritingStalePooledSessionAfterLiveRebindResolvesNewTarget() async throws {
        let host = FakeHost()
        host.closeAfterServe = nil
        host.reply = [
            "ok": true,
            "guest_id": "g_inherit_live_rebind",
            "features": ["multi_request": true],
            "agent": ["name": "old-agent", "target": "term_old"],
        ]
        let listLock = NSLock()
        var listedTarget = "term_old"
        var listedName = "old-agent"
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            let (target, name) = listLock.withLock { (listedTarget, listedName) }
            if line.contains("\"agent.list\"") {
                let body = #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"\#(target)","pane_id":"w1:p1","name":"\#(name)","agent":"omp","agent_status":"idle","guest_running":true}]}}"#
                return [Data((body + "\n").utf8)]
            }
            return [Data(#"{"id":"\#(id)","result":{}}"#.utf8 + [0x0a])]
        }

        let connector = host.connector(sessionAgeLimit: .seconds(120))
        let initial = GuestAccess(
            guestID: "g_inherit_live_rebind", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "old-agent", agentTarget: "term_old",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))

        // 1. An earlier transport warms the shared ReusableSession on term_old.
        let warmer = initial.transport(identity: identity, statements: nil, connector: connector)
        _ = try await warmer.roundTrip(#"{"id":"warm","method":"ping"}"#)
        XCTAssertEqual(host.hellos.count, 1)

        // 2. Host rebinds live to term_new without closing the parked session.
        listLock.withLock {
            listedTarget = "term_new"
            listedName = "new-agent"
        }
        host.reply = [
            "ok": true,
            "guest_id": "g_inherit_live_rebind",
            "features": ["multi_request": true],
            "agent": ["name": "new-agent", "target": "term_new"],
        ]

        // 3. A fresh client/view inherits the parked session with bindingState at rev 0.
        let store = LockedShares([initial])
        let bindingState = GuestAgentBindingState()
        let shareID = initial.id
        let transport = initial.transport(
            identity: identity, statements: nil, connector: connector,
            onAgentBinding: { binding in
                bindingState.record(binding)
                store.rebind(id: shareID, to: binding)
            })
        let client = HerdrClient(transport: transport)

        let outcome = try await GuestAccess.fetchSharedAgentListing(
            client: client,
            bindingState: bindingState,
            currentAccess: { store.shares.first ?? initial },
            onBindingObserved: { binding, rev in
                guard bindingState.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        guard case .resolved(let access, _, let shared, let rev) = outcome else {
            return XCTFail("expected resolved listing, got \(outcome)")
        }
        XCTAssertEqual(access.agentTarget, "term_new")
        XCTAssertEqual(access.agentName, "new-agent")
        XCTAssertEqual(shared?.terminalID, "term_new")
        XCTAssertEqual(rev, 2)
        XCTAssertEqual(host.hellos.count, 2)
        XCTAssertTrue(connector.sockets[0].closed)
    }

    /// A waiter queued behind an in-flight returning Noise handshake on a `multi_request`
    /// host must not discard a newer host rebind observation once its turn runs, and must
    /// ensure the older session is not reused afterward.
    func testQueuedHandshakeWaiterPreservesNewerRebindAndDropsStalePooledSession() async throws {
        let host = FakeHost()
        host.closeAfterServe = nil
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            return [Data(#"{"id":"\#(id)","result":{}}"#.utf8 + [0x0a])]
        }
        let baseConnector = host.connector(sessionAgeLimit: .seconds(120))
        let gate = HandshakeGateConnector(base: baseConnector, holdHandshakeIndex: 1)

        let initial = GuestAccess(
            guestID: "g_queued_waiter_reuse", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "old-agent", agentTarget: "term_old",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let store = LockedShares([initial])
        let bindingState = GuestAgentBindingState()
        let heard = RecordedBindings()
        let shareID = initial.id

        let transport = initial.transport(
            identity: identity, statements: nil, connector: gate,
            onAgentBinding: { binding in
                heard.append(binding)
                bindingState.record(binding)
                store.rebind(id: shareID, to: binding)
            })

        // 1. Handshake #1 starts while host is on term_old with multi_request: true, held at message-2.
        host.reply = [
            "ok": true,
            "guest_id": "g_queued_waiter_reuse",
            "features": ["multi_request": true],
            "agent": ["name": "old-agent", "target": "term_old"],
        ]
        let firstCall = Task { try await transport.roundTrip(#"{"id":"1","method":"ping"}"#) }
        try await gate.waitUntilHeld()

        // 2. Host rebinds to term_new while handshake #1 is held; a second roundTrip queues behind it.
        host.reply = [
            "ok": true,
            "guest_id": "g_queued_waiter_reuse",
            "features": ["multi_request": true],
            "agent": ["name": "new-agent", "target": "term_new"],
        ]
        let queuedWaiter = Task { try await transport.roundTrip(#"{"id":"2","method":"ping"}"#) }
        try await Task.sleep(nanoseconds: 100_000_000)

        // 3. Release handshake #1; both calls complete. Waiter observes term_new and preserves it.
        gate.releaseHeld()
        _ = try await firstCall.value
        _ = try await queuedWaiter.value

        XCTAssertEqual(store.shares.first?.agentTarget, "term_new")
        XCTAssertEqual(store.shares.first?.agentName, "new-agent")
        XCTAssertEqual(bindingState.latest, GuestAgentBinding(target: "term_new", name: "new-agent"))
        XCTAssertEqual(bindingState.revision, 2)
        XCTAssertEqual(heard.values.last, GuestAgentBinding(target: "term_new", name: "new-agent"))
        XCTAssertTrue(baseConnector.sockets[0].closed, "stale term_old session must not remain parked")

        // 4. A third roundTrip reuses term_new's session and never rolls back to term_old.
        _ = try await transport.roundTrip(#"{"id":"3","method":"ping"}"#)
        XCTAssertEqual(store.shares.first?.agentTarget, "term_new")
        XCTAssertEqual(bindingState.revision, 2)
        XCTAssertEqual(host.hellos.count, 2)
    }

    /// A stalled stream handshake (socket stops delivering frames during the Noise handshake)
    /// must time out at `connector.roundTripLimit`, close its opening socket, release the
    /// per-grant `ReusableSession` handshake gate, and unblock waiting healthy `roundTrip`
    /// requests (`agent.list`) so they dial and succeed.
    func testStalledStreamHandshakeTimesOutAtRoundTripLimitAndUnblocksHealthyRoundTrip() async throws {
        let host = FakeHost()
        host.reply = [
            "ok": true,
            "guest_id": "g_stalled_stream_gate",
            "agent": ["name": "alpha", "target": "term_1"],
        ]
        let listLine = #"{"id":"1","result":{"agents":[{"terminal_id":"term_1","pane_id":"w1:p1","name":"alpha","agent":"omp","agent_status":"idle","guest_running":true}]}}"#
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            if line.contains("\"agent.list\"") {
                let body = listLine.replacingOccurrences(of: "\"id\":\"1\"", with: "\"id\":\"\(id)\"")
                return [Data((body + "\n").utf8)]
            }
            return [Data(#"{"id":"\#(id)","result":{}}"#.utf8 + [0x0a])]
        }

        let healthyConnector = host.connector()
        let streamConnector = StallingFirstHandshakeConnector(
            base: healthyConnector,
            roundTripLimit: .milliseconds(150))
        let roundTripConnector = CustomLimitConnector(
            base: healthyConnector,
            roundTripLimit: .milliseconds(600))

        let streamTransport = RelayTransport(
            guestID: "g_stalled_stream_gate", endpoint: host.endpoint, identity: identity,
            connector: streamConnector)
        let roundTripTransport = RelayTransport(
            guestID: "g_stalled_stream_gate", endpoint: host.endpoint, identity: identity,
            connector: roundTripConnector)
        let client = HerdrClient(transport: roundTripTransport)

        // 1. Start a stream whose Noise handshake stalls after sending message-1.
        let streamTask = Task { () -> Result<Void, Error> in
            do {
                for try await _ in streamTransport.stream(#"{"id":"s","method":"pane.stream"}"#) {
                    break
                }
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        defer { streamTask.cancel() }
        await streamConnector.waitUntilFirstHandshakeStalled()

        // 2. After a brief delay, fire a healthy concurrent roundTrip (`agent.list`) on the
        // same grant. Once the stalled stream's 150ms admission deadline expires, it must close
        // its stalled socket and release the handshake gate so `agent.list` dials and succeeds.
        try await Task.sleep(nanoseconds: 30_000_000)
        let agents = try await client.agentList()
        XCTAssertEqual(agents.map(\.terminalID), ["term_1"])
        XCTAssertEqual(agents.map(\.name), ["alpha"])

        // 3. Verify the stalled stream ended with `TransportError.requestTimedOut`, closed its
        // stalled opening socket, and the healthy roundTrip dialed a fresh socket.
        let streamResult = await streamTask.value
        switch streamResult {
        case .failure(TransportError.requestTimedOut(let relayHost)):
            XCTAssertEqual(relayHost, "relay.test")
        default:
            XCTFail("expected stalled stream to fail with requestTimedOut, got \(streamResult)")
        }
        XCTAssertTrue(streamConnector.firstSocketClosed, "stalled opening socket must be closed on admission timeout")
        XCTAssertEqual(healthyConnector.sockets.count, 1, "healthy roundTrip must dial after stalled stream releases the gate")

        // 4. A subsequent roundTrip on the short-limit transport also succeeds immediately.
        let reply = try await streamTransport.roundTrip(#"{"id":"2","method":"ping"}"#)
        XCTAssertEqual(reply, #"{"id":"2","result":{}}"#)
    }

    /// A healthy stream whose Noise handshake completes within `connector.roundTripLimit` must
    /// stay alive well past `roundTripLimit` (the deadline bounds admission only, never the
    /// live stream).
    func testAdmittedStreamStaysAlivePastRoundTripLimit() async throws {
        let host = FakeHost()
        host.reply = [
            "ok": true,
            "guest_id": "g_long_lived_stream",
            "agent": ["name": "alpha", "target": "term_1"],
        ]
        host.holdReply = { _ in true }
        host.serve = { _ in [Data("{\"event\":\"after-limit\"}\n".utf8)] }

        let baseConnector = host.connector()
        let connector = CustomLimitConnector(base: baseConnector, roundTripLimit: .milliseconds(150))
        let transport = RelayTransport(
            guestID: "g_long_lived_stream", endpoint: host.endpoint, identity: identity,
            connector: connector)

        let streamTask = Task { () -> [String] in
            var lines: [String] = []
            for try await line in transport.stream(#"{"id":"s","method":"pane.stream"}"#) {
                lines.append(line)
            }
            return lines
        }
        defer { streamTask.cancel() }

        // Wait until admission completes and the stream request reaches the host.
        let waitDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while host.requests.isEmpty && ContinuousClock.now < waitDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(host.requests.count, 1, "stream should complete admission and send its request")

        // Stay idle well past roundTripLimit (150ms); admission deadline must not kill it.
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertFalse(baseConnector.sockets.first?.closed ?? true, "admitted stream socket must stay open past roundTripLimit")

        // Deliver a frame well after roundTripLimit and verify the stream receives it cleanly.
        try host.release()
        let received = try await streamTask.value
        XCTAssertEqual(received, [#"{"event":"after-limit"}"#])
    }

    // MARK: - Post-merge #1168 P1 regressions (F2, F3, F4)

    /// F2 (`late-commit`): holding `onBindingObserved` persistence while a newer stream hello
    /// saves `term_new`, then releasing the delayed callback, must NOT revert the store back
    /// to `term_old` and must NOT return `.resolved` for the overtaken `term_old` snapshot.
    func testLateOnBindingObservedNeverRevertsNewerRebindOrResolvesStaleSnapshot() async throws {
        let host = FakeHost()
        host.closeAfterServe = nil
        host.reply = [
            "ok": true,
            "guest_id": "g_late_commit",
            "features": ["multi_request": true],
            "agent": ["name": "old-agent", "target": "term_old"],
        ]
        let stateLock = NSLock()
        var currentTarget = "term_old"
        var currentName = "old-agent"
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            if line.contains("\"agent.list\"") {
                let (t, n) = stateLock.withLock { (currentTarget, currentName) }
                let body = #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"\#(t)","pane_id":"w1:p1","name":"\#(n)","agent":"omp","agent_status":"idle","guest_running":true}]}}"#
                return [Data((body + "\n").utf8)]
            }
            return [Data(#"{"id":"\#(id)","result":{}}"#.utf8 + [0x0a])]
        }

        let initial = GuestAccess(
            guestID: "g_late_commit", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "old-agent", agentTarget: "term_old",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let store = LockedShares([initial])
        let bindingState = GuestAgentBindingState()
        let shareID = initial.id

        let transport = initial.transport(
            identity: identity, statements: nil, connector: host.connector(),
            onAgentBinding: { binding in
                bindingState.record(binding)
                store.rebind(id: shareID, to: binding)
            })
        let client = HerdrClient(transport: transport)

        // 1. Warm the pooled session on term_old (rev 1).
        _ = try await transport.roundTrip(#"{"id":"warm","method":"ping"}"#)
        XCTAssertEqual(bindingState.revision, 1)

        // 2. Start fetchSharedAgentListing; pause its first `onBindingObserved` callback
        // right after snapshot(term_old, rev 1) is taken.
        let gate = AsyncPauseGate()
        let fetchTask = Task {
            try await GuestAccess.fetchSharedAgentListing(
                client: client,
                bindingState: bindingState,
                currentAccess: { store.shares.first ?? initial },
                onBindingObserved: { binding, rev in
                    await gate.pauseOnce()
                    guard bindingState.revision == rev else { return }
                    store.rebind(id: shareID, to: binding)
                })
        }
        await gate.waitUntilPaused()

        // 3. While old `onBindingObserved(term_old)` is suspended, host rebinds to term_new
        // and a concurrent stream hello observes and commits term_new (rev 2).
        stateLock.withLock {
            currentTarget = "term_new"
            currentName = "new-agent"
        }
        host.reply = [
            "ok": true,
            "guest_id": "g_late_commit",
            "features": ["multi_request": true],
            "agent": ["name": "new-agent", "target": "term_new"],
        ]
        for try await _ in transport.stream(#"{"id":"s","method":"pane.stream"}"#) { break }
        XCTAssertEqual(store.shares.first?.agentTarget, "term_new")
        XCTAssertEqual(bindingState.revision, 2)

        // 4. Release the delayed old `onBindingObserved` callback.
        gate.release()
        let outcome = try await fetchTask.value

        XCTAssertEqual(store.shares.first?.agentTarget, "term_new",
                       "delayed onBindingObserved must not revert store from term_new back to term_old")
        XCTAssertEqual(store.shares.first?.agentName, "new-agent")
        switch outcome {
        case .resolved(let current, _, let shared, let rev):
            XCTAssertEqual(current.agentTarget, "term_new",
                           "must not return .resolved for overtaken term_old snapshot")
            XCTAssertEqual(shared?.terminalID, "term_new")
            XCTAssertEqual(rev, 2)
        case .superseded(let current, let rev):
            XCTAssertEqual(current.agentTarget, "term_new")
            XCTAssertEqual(rev, 2)
        }
    }

    /// F3 (`pooled-rename`): after `agent.list` learns a rename (`alpha` -> `beta`) on a
    /// reused `multi_request` session, a second transport claiming the parked socket must not
    /// replay `alpha` from `reused.reply` and revert the saved name.
    func testPooledSessionNeverReplaysOldHelloNameAfterListedRename() async throws {
        let host = FakeHost()
        host.closeAfterServe = nil
        host.reply = [
            "ok": true,
            "guest_id": "g_pooled_rename",
            "features": ["multi_request": true],
            "agent": ["name": "alpha", "target": "term_1"],
        ]
        let nameLock = NSLock()
        var listedName = "alpha"
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            if line.contains("\"agent.list\"") {
                let name = nameLock.withLock { listedName }
                let body = #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"term_1","pane_id":"w1:p1","name":"\#(name)","agent":"omp","agent_status":"idle","guest_running":true}]}}"#
                return [Data((body + "\n").utf8)]
            }
            return [Data(#"{"id":"\#(id)","result":{}}"#.utf8 + [0x0a])]
        }

        let connector = host.connector(sessionAgeLimit: .seconds(120))
        let initial = GuestAccess(
            guestID: "g_pooled_rename", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "alpha", agentTarget: "term_1",
            endpoint: host.endpoint, acceptedAt: Date(timeIntervalSince1970: 1))
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rebind-pooled-rename-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ContentCache(root: dir)
        let scope = cache.scope(share: initial.id, sharedTarget: initial.agentTarget, sharedName: initial.agentName)
        let store = LockedShares([initial])
        let bindingState1 = GuestAgentBindingState()
        let shareID = initial.id

        let transport1 = initial.transport(
            identity: identity, statements: nil, connector: connector,
            onAgentBinding: { binding in
                bindingState1.record(binding)
                scope.updateSharedAgent(target: binding.target, name: binding.name)
                store.rebind(id: shareID, to: binding)
            })
        let client1 = HerdrClient(transport: transport1, contentCache: scope)

        // 1. Open and park multi_request session with hello name "alpha".
        let firstOutcome = try await GuestAccess.fetchSharedAgentListing(
            client: client1,
            bindingState: bindingState1,
            currentAccess: { store.shares.first ?? initial },
            onBindingObserved: { binding, rev in
                guard bindingState1.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        guard case .resolved = firstOutcome else { return XCTFail("expected resolved") }
        XCTAssertEqual(host.hellos.count, 1)
        XCTAssertEqual(store.shares.first?.agentName, "alpha")

        // 2. Owner renames the agent to "beta" on the same terminal; agent.list learns "beta"
        // over the reused socket without a new handshake.
        nameLock.withLock { listedName = "beta" }
        let secondOutcome = try await GuestAccess.fetchSharedAgentListing(
            client: client1,
            bindingState: bindingState1,
            currentAccess: { store.shares.first ?? initial },
            onBindingObserved: { binding, rev in
                guard bindingState1.revision == rev else { return }
                store.rebind(id: shareID, to: binding)
            })
        guard case .resolved(let current, let agents, _, let rev) = secondOutcome else {
            return XCTFail("expected resolved")
        }
        let renamed = try XCTUnwrap(current.renamed(listing: agents))
        XCTAssertEqual(renamed.agentName, "beta")
        store.update(renamed)
        scope.updateSharedAgent(target: renamed.agentTarget, name: renamed.agentName)
        client1.noteListedAgentRename(target: renamed.agentTarget, name: renamed.agentName)
        bindingState1.noteListedRename(target: renamed.agentTarget, name: renamed.agentName, at: rev)
        XCTAssertEqual(host.hellos.count, 1, "still using parked session without a second handshake")

        // 3. Reopening the share creates a second RelayTransport that inherits the parked socket.
        let heard2 = RecordedBindings()
        let transport2 = renamed.transport(
            identity: identity, statements: nil, connector: connector,
            onAgentBinding: { binding in
                heard2.append(binding)
                scope.updateSharedAgent(target: binding.target, name: binding.name)
                store.rebind(id: shareID, to: binding)
            })
        _ = try await transport2.roundTrip(#"{"id":"reopen","method":"ping"}"#)

        XCTAssertEqual(host.hellos.count, 1, "second transport reused parked socket")
        XCTAssertEqual(store.shares.first?.agentName, "beta",
                       "inheriting parked session must not replay old hello name alpha and revert beta")
        XCTAssertEqual(scope.sharedName, "beta")
        XCTAssertEqual(heard2.values.last?.name, "beta")

        // 4. A subsequent FRESH handshake carrying a newer host name ("gamma") still updates.
        host.reply = [
            "ok": true,
            "guest_id": "g_pooled_rename",
            "features": ["multi_request": true],
            "agent": ["name": "gamma", "target": "term_1"],
        ]
        transport2.dropReusedSession()
        _ = try await transport2.roundTrip(#"{"id":"fresh","method":"ping"}"#)
        XCTAssertEqual(host.hellos.count, 2, "fresh handshake after dropping reused session")
        XCTAssertEqual(store.shares.first?.agentName, "gamma")
        XCTAssertEqual(scope.sharedName, "gamma")
        XCTAssertEqual(heard2.values.last?.name, "gamma")
    }

    /// F4 (`equal-budget admission`): with equal 500 ms `roundTripLimit` on both a stalled
    /// stream and a healthy 200 ms `roundTrip`, the healthy call must not spend its own
    /// budget waiting on the stalled stream and time out without dialing.
    func testEqualBudgetHealthyRoundTripSucceedsBehindStalledStream() async throws {
        let host = FakeHost()
        host.reply = [
            "ok": true,
            "guest_id": "g_equal_budget",
            "agent": ["name": "alpha", "target": "term_1"],
        ]
        host.serve = { line in
            let id = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["id"] as? String ?? "1"
            let body = #"{"id":"\#(id)","result":{"agents":[{"terminal_id":"term_1","pane_id":"w1:p1","name":"alpha","agent":"omp","agent_status":"idle","guest_running":true}]}}"#
            return [Data((body + "\n").utf8)]
        }

        let budget: Duration = .milliseconds(500)
        let baseHealthy = host.connector()
        let streamConnector = StallingFirstHandshakeConnector(base: baseHealthy, roundTripLimit: budget)
        let healthyConnector = DelayedHandshakeConnector(
            base: baseHealthy, handshakeDelay: .milliseconds(200), roundTripLimit: budget)

        let streamTransport = RelayTransport(
            guestID: "g_equal_budget", endpoint: host.endpoint, identity: identity, connector: streamConnector)
        let roundTripTransport = RelayTransport(
            guestID: "g_equal_budget", endpoint: host.endpoint, identity: identity, connector: healthyConnector)
        let client = HerdrClient(transport: roundTripTransport)

        let streamTask = Task { () -> Result<Void, Error> in
            do {
                for try await _ in streamTransport.stream(#"{"id":"s","method":"pane.stream"}"#) { break }
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        defer { streamTask.cancel() }
        await streamConnector.waitUntilFirstHandshakeStalled()

        try await Task.sleep(nanoseconds: 15_000_000)
        let agents = try await client.agentList()
        XCTAssertEqual(agents.map(\.terminalID), ["term_1"])
        XCTAssertEqual(baseHealthy.sockets.count, 1, "healthy roundTrip must dial and succeed")

        let streamResult = await streamTask.value
        switch streamResult {
        case .failure(TransportError.requestTimedOut):
            break
        default:
            XCTFail("expected stalled stream to fail with requestTimedOut, got \(streamResult)")
        }
        XCTAssertTrue(streamConnector.firstSocketClosed)
    }

    /// F6: single shared-agent matching selector matches `terminal_id` or `pane_id` first
    /// and falls back to `name` ONLY when `terminal_id` is absent or empty, identically in
    /// `GuestAccess.selectSharedAgent` and `ContentCacheScope.keepingOnlyAgent`.
    func testSharedAgentSelectorPrecedenceMatchesBetweenListingAndContentCache() throws {
        let access = GuestAccess(
            guestID: "g_sel", guestName: "guest", machineLabel: "Host",
            ownerName: "Owner", agentName: "alpha", agentTarget: "term_new",
            endpoint: FakeHost().endpoint, acceptedAt: Date(timeIntervalSince1970: 1))

        // 1. Same name on a different non-empty terminal_id must NOT match by name.
        let wrongTerminalLine = #"{"id":"1","result":{"agents":[{"terminal_id":"term_old","pane_id":"w1:p1","name":"alpha"}]}}"#
        let wrongAgents = try JSONDecoder().decode(
            [AgentInfo].self,
            from: Data(#"[{"terminal_id":"term_old","pane_id":"w1:p1","name":"alpha"}]"#.utf8))
        XCTAssertNil(access.selectSharedAgent(in: wrongAgents))
        let filteredWrong = try XCTUnwrap(ContentCacheScope.keepingOnlyAgent("term_new", named: "alpha", in: wrongTerminalLine))
        let wrongJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: filteredWrong) as? [String: Any])
        XCTAssertEqual(((wrongJSON["result"] as? [String: Any])?["agents"] as? [[String: Any]])?.count, 0)

        // 2. Absent or empty terminal_id falls back to name.
        let omittedTIDLine = #"{"id":"1","result":{"agents":[{"pane_id":"w1:p1","name":"alpha"}]}}"#
        let omittedAgents = try JSONDecoder().decode(
            [AgentInfo].self,
            from: Data(#"[{"pane_id":"w1:p1","name":"alpha"}]"#.utf8))
        XCTAssertEqual(access.selectSharedAgent(in: omittedAgents)?.name, "alpha")
        let filteredOmitted = try XCTUnwrap(ContentCacheScope.keepingOnlyAgent("term_new", named: "alpha", in: omittedTIDLine))
        let omittedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: filteredOmitted) as? [String: Any])
        XCTAssertEqual(((omittedJSON["result"] as? [String: Any])?["agents"] as? [[String: Any]])?.count, 1)

        // 3. Exact terminal_id match wins over an earlier name-only row.
        let bothLine = #"{"id":"1","result":{"agents":[{"pane_id":"w1:p1","name":"alpha"},{"terminal_id":"term_new","pane_id":"w1:p2","name":"beta"}]}}"#
        let bothAgents = try JSONDecoder().decode(
            [AgentInfo].self,
            from: Data(#"[{"pane_id":"w1:p1","name":"alpha"},{"terminal_id":"term_new","pane_id":"w1:p2","name":"beta"}]"#.utf8))
        XCTAssertEqual(access.selectSharedAgent(in: bothAgents)?.terminalID, "term_new")
        let filteredBoth = try XCTUnwrap(ContentCacheScope.keepingOnlyAgent("term_new", named: "alpha", in: bothLine))
        let bothJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: filteredBoth) as? [String: Any])
        let keptBoth = (bothJSON["result"] as? [String: Any])?["agents"] as? [[String: Any]]
        XCTAssertEqual(keptBoth?.count, 1)
        XCTAssertEqual(keptBoth?.first?["terminal_id"] as? String, "term_new")
    }
}

/// Connector whose first `connect(to:)` returns a `FakeRelaySocket` that accepts message-1
/// and never replies (stalling the Noise handshake until `close()` is called); every later
/// `connect(to:)` delegates to `base`.
private final class StallingFirstHandshakeConnector: RelaySocketConnector, @unchecked Sendable {
    private let base: RelaySocketConnector
    let roundTripLimit: Duration
    private let lock = NSLock()
    private var connects = 0
    private var stalledSocket: FakeRelaySocket?
    private var message1Seen = false
    private var stalledWaiter: CheckedContinuation<Void, Never>?

    init(base: RelaySocketConnector, roundTripLimit: Duration) {
        self.base = base
        self.roundTripLimit = roundTripLimit
    }

    var sessionIdleLimit: Duration { base.sessionIdleLimit }
    var sessionAgeLimit: Duration { base.sessionAgeLimit }

    var firstSocketClosed: Bool {
        lock.withLock { stalledSocket?.closed ?? false }
    }

    func connect(to url: URL) -> RelaySocket {
        let isFirst = lock.withLock { () -> Bool in
            connects += 1
            return connects == 1
        }
        guard isFirst else { return base.connect(to: url) }
        let socket = FakeRelaySocket()
        socket.onSend = { [weak self] _, _ in
            guard let self else { return }
            let waiter = self.lock.withLock { () -> CheckedContinuation<Void, Never>? in
                self.message1Seen = true
                defer { self.stalledWaiter = nil }
                return self.stalledWaiter
            }
            waiter?.resume()
        }
        lock.withLock { stalledSocket = socket }
        return socket
    }

    func waitUntilFirstHandshakeStalled() async {
        await withCheckedContinuation { continuation in
            let already = lock.withLock { () -> Bool in
                if message1Seen { return true }
                stalledWaiter = continuation
                return false
            }
            if already { continuation.resume() }
        }
    }
}

private struct CustomLimitConnector: RelaySocketConnector, @unchecked Sendable {
    let base: RelaySocketConnector
    let roundTripLimit: Duration
    var sessionIdleLimit: Duration { base.sessionIdleLimit }
    var sessionAgeLimit: Duration { base.sessionAgeLimit }
    func connect(to url: URL) -> RelaySocket { base.connect(to: url) }
}

/// Wraps a `FakeConnector` and holds delivering message-2 on the `holdHandshakeIndex`-th
/// socket (1-based) until `releaseHeld()` is called, simulating a delayed older hello.
private final class HandshakeGateConnector: RelaySocketConnector, @unchecked Sendable {
    private let base: FakeConnector
    private let holdHandshakeIndex: Int
    private let customRoundTripLimit: Duration?
    private let lock = NSLock()
    private var count = 0
    private var heldSocket: DelayedMessage2Socket?
    private var heldReady: CheckedContinuation<Void, Never>?
    private var isHeld = false

    init(base: FakeConnector, holdHandshakeIndex: Int, roundTripLimit: Duration? = nil) {
        self.base = base
        self.holdHandshakeIndex = holdHandshakeIndex
        self.customRoundTripLimit = roundTripLimit
    }

    var roundTripLimit: Duration { customRoundTripLimit ?? base.roundTripLimit }
    var sessionIdleLimit: Duration { base.sessionIdleLimit }
    var sessionAgeLimit: Duration { base.sessionAgeLimit }

    func connect(to url: URL) -> RelaySocket {
        let raw = base.connect(to: url)
        let index = lock.withLock { () -> Int in count += 1; return count }
        guard index == holdHandshakeIndex else { return raw }
        let wrapped = DelayedMessage2Socket(base: raw) { [weak self] in
            self?.markHeld()
        }
        lock.withLock { heldSocket = wrapped }
        return wrapped
    }

    private func markHeld() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            isHeld = true
            defer { heldReady = nil }
            return heldReady
        }
        waiter?.resume()
    }

    func waitUntilHeld() async throws {
        await withCheckedContinuation { continuation in
            let already = lock.withLock { () -> Bool in
                if isHeld { return true }
                heldReady = continuation
                return false
            }
            if already { continuation.resume() }
        }
    }

    func releaseHeld() {
        let socket = lock.withLock { heldSocket }
        socket?.releaseMessage2()
    }
}

private final class DelayedMessage2Socket: RelaySocket, @unchecked Sendable {
    private let base: RelaySocket
    private let onHeld: @Sendable () -> Void
    private let lock = NSLock()
    private var firstReceive = true
    private var released = false
    private var closed = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(base: RelaySocket, onHeld: @escaping @Sendable () -> Void) {
        self.base = base
        self.onHeld = onHeld
    }

    func send(_ message: Data) async throws {
        try await base.send(message)
    }

    func receive() async throws -> RelaySocketEvent {
        let event = try await base.receive()
        let shouldHold = lock.withLock { () -> Bool in
            guard firstReceive else { return false }
            firstReceive = false
            return !released && !closed
        }
        if shouldHold {
            onHeld()
            await withCheckedContinuation { continuation in
                let done = lock.withLock { () -> Bool in
                    if released || closed { return true }
                    waiter = continuation
                    return false
                }
                if done { continuation.resume() }
            }
            if lock.withLock({ closed }) {
                return .closed(code: 1000, reason: nil)
            }
        }
        return event
    }

    func releaseMessage2() {
        let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { waiter = nil }
            return waiter
        }
        pending?.resume()
    }

    func close() {
        let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            closed = true
            defer { waiter = nil }
            return waiter
        }
        pending?.resume()
        base.close()
    }
}

private struct StaticStatementSource: GuestStatementSource {
    let host: String
    func statement(for host: String) async throws -> StatementCache.Statement {
        StatementCache.Statement(host: host, jws: "hdr.payload.sig", expires: Date().addingTimeInterval(600))
    }
}

private final class AsyncPauseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimedOnce = false
    private var paused = false
    private var released = false
    private var pauseWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func pauseOnce() async {
        let shouldPause = lock.withLock { () -> Bool in
            guard !claimedOnce else { return false }
            claimedOnce = true
            return true
        }
        if shouldPause {
            await pause()
        }
    }

    func pause() async {
        let notify = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            paused = true
            defer { pauseWaiter = nil }
            return pauseWaiter
        }
        notify?.resume()
        await withCheckedContinuation { continuation in
            let done = lock.withLock { () -> Bool in
                if released { return true }
                releaseWaiter = continuation
                return false
            }
            if done { continuation.resume() }
        }
    }

    func waitUntilPaused() async {
        await withCheckedContinuation { continuation in
            let already = lock.withLock { () -> Bool in
                if paused { return true }
                pauseWaiter = continuation
                return false
            }
            if already { continuation.resume() }
        }
    }

    func release() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { releaseWaiter = nil }
            return releaseWaiter
        }
        waiter?.resume()
    }
}

private final class DelayedHandshakeConnector: RelaySocketConnector, @unchecked Sendable {
    private let base: RelaySocketConnector
    private let handshakeDelay: Duration
    let roundTripLimit: Duration

    init(base: RelaySocketConnector, handshakeDelay: Duration, roundTripLimit: Duration) {
        self.base = base
        self.handshakeDelay = handshakeDelay
        self.roundTripLimit = roundTripLimit
    }

    var sessionIdleLimit: Duration { base.sessionIdleLimit }
    var sessionAgeLimit: Duration { base.sessionAgeLimit }

    func connect(to url: URL) -> RelaySocket {
        DelayedFirstReceiveSocket(base: base.connect(to: url), delay: handshakeDelay)
    }
}

private final class DelayedFirstReceiveSocket: RelaySocket, @unchecked Sendable {
    private let base: RelaySocket
    private let delay: Duration
    private let lock = NSLock()
    private var first = true

    init(base: RelaySocket, delay: Duration) {
        self.base = base
        self.delay = delay
    }

    func send(_ message: Data) async throws {
        try await base.send(message)
    }

    func receive() async throws -> RelaySocketEvent {
        let shouldDelay = lock.withLock { () -> Bool in
            guard first else { return false }
            first = false
            return true
        }
        if shouldDelay {
            try await Task.sleep(for: delay)
        }
        return try await base.receive()
    }

    func close() {
        base.close()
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
