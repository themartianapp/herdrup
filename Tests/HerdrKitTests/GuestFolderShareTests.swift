import Crypto
import Foundation
import XCTest
@testable import HerdrKit

/// Dynamic Folder Sharing for Guests (`jerryfane/herdr#870`): wire contract, owner RPCs,
/// invite parsing (+ 250-input deterministic seeded property/fuzz pass), guest session
/// hello & `agent.list`, `ContentCache`, `GuestGram`, `GuestPushRoute`, and `AccountShares`.
final class GuestFolderShareTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_790_000_000)

    // MARK: - Ping capability

    func testServerCapabilitiesDecodesGuestFolderShareLeniently() throws {
        let on = try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{"guest_folder_share":true}"#.utf8))
        XCTAssertTrue(on.guestFolderShare)

        let off = try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{"guest_folder_share":false}"#.utf8))
        XCTAssertFalse(off.guestFolderShare)

        let legacy = try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{}"#.utf8))
        XCTAssertFalse(legacy.guestFolderShare, "older daemons omit guest_folder_share and default false")
    }

    // MARK: - Owner RPCs

    func testGuestListDecodesFolderAndSingleAgentGrantsAndSendsIncludeFolders() async throws {
        let reply = #"""
        {"id":"1","result":{"type":"guest_list",
          "guests":[
            {"guest_id":"g-single","name":"alice","fingerprint":"SHA256:aaaa","device":"iPhone",
             "grant":{"terminal_id":"t1","agent_name":"enyo","agent_kind":"omp",
                      "agent_session":{"source":"hook","agent":"omp","kind":"session_id","value":"s1"}},
             "created_ms":100,"last_seen_ms":200,"revoked":false,"share_gram":true},
            {"guest_id":"g-folder","name":"bob","fingerprint":"SHA256:bbbb","device":"iPad",
             "grant":{"terminal_id":"","agent_name":null,"agent_kind":null,"agent_session":null,
                      "folder_id":"f-backend","folder_name":"Backend",
                      "folder_members":["api","worker"],"folder_deleted":false},
             "created_ms":150,"last_seen_ms":300,"revoked":false,"share_gram":true,"account_bound":true,"person":"acct-bob"},
            {"guest_id":"g-empty","name":"carol","fingerprint":"SHA256:cccc","device":"iPhone",
             "grant":{"terminal_id":"","folder_id":"f-empty","folder_name":"Staging",
                      "folder_members":[],"folder_deleted":false},
             "created_ms":160,"revoked":false},
            {"guest_id":"g-deleted","name":"dave","fingerprint":"SHA256:dddd","device":"iPhone",
             "grant":{"folder_id":"f-gone","folder_name":"Old Squad","folder_members":[],"folder_deleted":true},
             "created_ms":170,"revoked":false}
          ],
          "invites":[
            {"invite_id":"inv-f1","name":"erin","share_gram":true,
             "grant":{"terminal_id":"","agent_name":null,"agent_session":null,
                      "folder_id":"f-backend","folder_name":"Backend","folder_members":["api","worker"],"folder_deleted":false},
             "owner_name":"Jerry","machine_label":"Studio","created_ms":200,"expires_ms":9999999999999,"used_by":null}
          ],
          "link":{"state":"up"}}}
        """#
        let t = RecordingTransport(reply: reply)
        let listing = try await HerdrClient(transport: t).guestList()

        let (method, params) = try t.last()
        XCTAssertEqual(method, "guest.list")
        XCTAssertEqual(params["include_folders"] as? Bool, true)
        XCTAssertNil(params["machine"])

        XCTAssertEqual(listing.guests.count, 4)
        let single = listing.guests[0]
        XCTAssertEqual(single.grant?.isFolder, false)
        XCTAssertEqual(single.grant?.terminalID, "t1")
        XCTAssertEqual(single.grant?.agentName, "enyo")
        XCTAssertEqual(single.grant?.agentKind, "omp")
        XCTAssertEqual(single.grant?.displayTitle, "enyo")

        let folder = listing.guests[1]
        XCTAssertEqual(folder.grant?.isFolder, true)
        XCTAssertNil(folder.grant?.terminalID, "empty terminal_id normalizes to nil for folder grants")
        XCTAssertNil(folder.grant?.agentName)
        XCTAssertEqual(folder.grant?.folderID, "f-backend")
        XCTAssertEqual(folder.grant?.folderName, "Backend")
        XCTAssertEqual(folder.grant?.folderMembers, ["api", "worker"])
        XCTAssertEqual(folder.grant?.folderDeleted, false)
        XCTAssertEqual(folder.grant?.displayTitle, "Backend")
        XCTAssertTrue(folder.grant?.matches(terminalID: "t-any", agentName: "api") == true)
        XCTAssertFalse(folder.grant?.matches(terminalID: "t-any", agentName: "other") == true)

        let empty = listing.guests[2]
        XCTAssertEqual(empty.grant?.isFolder, true)
        XCTAssertEqual(empty.grant?.folderMembers, [])
        XCTAssertEqual(empty.grant?.folderDeleted, false)
        XCTAssertFalse(empty.grant?.matches(terminalID: "t1", agentName: "api") == true)

        let deleted = listing.guests[3]
        XCTAssertEqual(deleted.grant?.isFolder, true)
        XCTAssertEqual(deleted.grant?.folderDeleted, true)
        XCTAssertFalse(deleted.grant?.matches(terminalID: "t1", agentName: "api") == true,
                       "deleted folder grants never match live agents")

        XCTAssertEqual(listing.invites.count, 1)
        XCTAssertEqual(listing.invites[0].grant?.folderID, "f-backend")
        XCTAssertEqual(listing.invites[0].grant?.folderName, "Backend")
    }

    func testGuestInviteCreateForFolderSendsFolderIDWithoutTarget() async throws {
        let reply = #"""
        {"id":"1","result":{"type":"guest_invite",
          "invite":{"invite_id":"inv-f1","name":"bob","owner_name":"Jerry","machine_label":"Studio",
                    "grant":{"terminal_id":"","agent_name":null,"agent_session":null,
                             "folder_id":"f-backend","folder_name":"Backend","folder_members":["api"],"folder_deleted":false},
                    "created_ms":1000,"expires_ms":86401000,"used_by":null,"share_gram":true},
          "url":"herdrup://guest-invite#eyJ2IjoxfQ",
          "web_url":"https://guest.herdrup.app/i/eyJ2IjoxfQ"}}
        """#
        let t = RecordingTransport(reply: reply)
        let client = HerdrClient(transport: t)

        let created = try await client.guestInviteCreate(
            folderID: "f-backend", resolveFolderName: true, name: "bob", ownerName: "Jerry",
            machineLabel: "Studio", ttlSecs: 7200, shareGram: true, machineLabelRev: 4)

        let (method, params) = try t.last()
        XCTAssertEqual(method, "guest.invite.create")
        XCTAssertEqual(params["folder_id"] as? String, "f-backend")
        XCTAssertNil(params["target"], "folder_id and target are mutually exclusive")
        XCTAssertEqual(params["resolve_folder_name"] as? Bool, true)
        XCTAssertEqual(params["name"] as? String, "bob")
        XCTAssertEqual(params["owner_name"] as? String, "Jerry")
        XCTAssertEqual(params["machine_label"] as? String, "Studio")
        XCTAssertEqual(params["ttl_secs"] as? Int, 7200)
        XCTAssertEqual(params["share_gram"] as? Bool, true)
        XCTAssertEqual(params["machine_label_rev"] as? Int, 4)
        XCTAssertEqual(created.invite.grant?.folderID, "f-backend")

        // Without resolveFolderName: omitted from wire params.
        _ = try await client.guestInviteCreate(
            folderID: "f-backend", name: "bob", ownerName: "Jerry", machineLabel: "Studio")
        let (_, defaultParams) = try t.last()
        XCTAssertEqual(defaultParams["folder_id"] as? String, "f-backend")
        XCTAssertNil(defaultParams["target"])
        XCTAssertNil(defaultParams["resolve_folder_name"])

        // Single-agent invite: sends target, never folder_id or resolve_folder_name.
        _ = try await client.guestInviteCreate(
            target: "w1:p1", name: "alice", ownerName: "Jerry", machineLabel: "Studio")
        let (_, agentParams) = try t.last()
        XCTAssertEqual(agentParams["target"] as? String, "w1:p1")
        XCTAssertNil(agentParams["folder_id"])
        XCTAssertNil(agentParams["resolve_folder_name"])
    }

    func testGuestRelabelMachineSendsIncludeFoldersTrueAndDecodesFolderRows() async throws {
        let reply = #"""
        {"id":"1","result":{"type":"guest_relabeled",
          "guests":[{"guest_id":"g-f1","name":"bob","grant":{"folder_id":"f-backend","folder_name":"Backend"}}],
          "invites":[{"invite_id":"inv-f1","name":"erin","grant":{"folder_id":"f-backend","folder_name":"Backend"}}]}}
        """#
        let t = RecordingTransport(reply: reply)
        let relabeled = try await HerdrClient(transport: t).guestRelabelMachine(
            machineLabel: "New Studio", machineLabelRev: 9, machine: "peer-1")

        let (method, params) = try t.last()
        XCTAssertEqual(method, "guest.update")
        XCTAssertEqual(params["machine_label"] as? String, "New Studio")
        XCTAssertEqual(params["machine_label_rev"] as? Int, 9)
        XCTAssertEqual(params["include_folders"] as? Bool, true,
                       "host-wide machine_label relabel must pass include_folders: true")
        XCTAssertEqual(params["machine"] as? String, "peer-1")
        XCTAssertNil(params["guest_id"])
        XCTAssertNil(params["invite_id"])
        XCTAssertEqual(relabeled.guests.first?.grant?.folderID, "f-backend")
        XCTAssertEqual(relabeled.invites.first?.grant?.folderID, "f-backend")
    }

    func testAuditDecodesFolderIDAndAgentName() async throws {
        let reply = #"""
        {"id":"1","result":{"type":"guest_audit","entries":[
          {"ts_ms":500,"guest_id":"g-f1","name":"bob","event":"prompt","pane":"t-api",
           "folder_id":"f-backend","agent_name":"api","text":"check logs"}
        ]}}
        """#
        let entries = try await HerdrClient(transport: RecordingTransport(reply: reply)).guestAudit()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].folderID, "f-backend")
        XCTAssertEqual(entries[0].agentName, "api")
    }

    // MARK: - Folder invite URL parsing, round-trip, and seeded property/fuzz pass

    private static func folderFields(overriding changes: [String: Any] = [:]) -> [String: Any] {
        var fields: [String: Any] = [
            "v": 1,
            "relay": "https://guest.herdrup.app",
            "host_id": Base64URL.encode(Data(repeating: 0x11, count: 16)),
            "host_pub": Base64URL.encode(Data(repeating: 0x22, count: 32)),
            "invite_id": Base64URL.encode(Data(repeating: 0x33, count: 16)),
            "secret": Base64URL.encode(Data(repeating: 0x44, count: 32)),
            "machine_label": "Jerry's Mac Studio",
            "owner_name": "Jerry",
            "agent_name": NSNull(),
            "folder_id": "f-backend",
            "folder_name": "Backend",
            "guest_name": "plotarmordev",
            "expires_unix": Int(now.timeIntervalSince1970) + 86_400,
            "acct": 1,
        ]
        for (key, value) in changes { fields[key] = value }
        return fields
    }

    private static func encodePayload(_ fields: [String: Any]) -> String {
        Base64URL.encode(try! JSONSerialization.data(withJSONObject: fields))
    }

    func testFolderInviteParsesAndRoundTripsAllForms() async throws {
        let payload = Self.encodePayload(Self.folderFields())
        let app = try GuestInvite.parse("herdrup://guest-invite#\(payload)", now: Self.now)
        let path = try GuestInvite.parse("https://guest.herdrup.app/i/\(payload)", now: Self.now)
        let fragment = try GuestInvite.parse("https://guest.herdrup.app/i#\(payload)", now: Self.now)
        XCTAssertEqual(app, path)
        XCTAssertEqual(app, fragment)
        XCTAssertTrue(app.isFolder)
        XCTAssertNil(app.agentName)
        XCTAssertEqual(app.folderID, "f-backend")
        XCTAssertEqual(app.folderName, "Backend")
        XCTAssertEqual(app.displayTargetName, "Backend")
        XCTAssertTrue(app.acceptsAccount)

        // Round-trip via .appLink and .webLink
        XCTAssertEqual(try GuestInvite.parse(app.appLink.absoluteString, now: Self.now), app)
        XCTAssertEqual(try GuestInvite.parse(app.webLink.absoluteString, now: Self.now), app)

        // Short sealed link carrying a folder invite
        let shortID = "k7Qp2xRmA1bC"
        let shortKey = Data((1...16).map { UInt8($0) })
        let sealed = try AES.GCM.seal(
            JSONSerialization.data(withJSONObject: Self.folderFields()),
            using: SymmetricKey(data: shortKey),
            authenticating: Data(shortID.utf8)
        ).combined!
        let shortURL = "https://guest.herdrup.app/i/\(shortID)\(Base64URL.encode(shortKey))"
        let resolved = try await GuestInvite.resolve(shortURL, now: Self.now) { _ in sealed }
        XCTAssertEqual(resolved, app)

        // Folder invite omitting folder_name falls back to folder_id
        var noName = Self.folderFields()
        noName.removeValue(forKey: "folder_name")
        let parsedNoName = try GuestInvite.parse("herdrup://guest-invite#\(Self.encodePayload(noName))", now: Self.now)
        XCTAssertTrue(parsedNoName.isFolder)
        XCTAssertEqual(parsedNoName.folderID, "f-backend")
        XCTAssertNil(parsedNoName.folderName)
        XCTAssertEqual(parsedNoName.displayTargetName, "f-backend")
    }

    func testFolderInviteRejectsMutuallyExclusiveAndInvalidFields() {
        // Both agent_name and folder_id
        let both = Self.folderFields(overriding: ["agent_name": "llm-opt"])
        XCTAssertThrowsError(try GuestInvite.parse("herdrup://guest-invite#\(Self.encodePayload(both))", now: Self.now)) {
            XCTAssertEqual($0 as? GuestInvite.Failure, .malformed("agent_name"))
        }

        // Neither agent_name nor folder_id
        var neither = Self.folderFields()
        neither.removeValue(forKey: "folder_id")
        neither.removeValue(forKey: "folder_name")
        XCTAssertThrowsError(try GuestInvite.parse("herdrup://guest-invite#\(Self.encodePayload(neither))", now: Self.now)) {
            XCTAssertEqual($0 as? GuestInvite.Failure, .malformed("agent_name"))
        }

        // Stray folder_name on a single-agent invite
        var strayFolderName = Self.folderFields(overriding: ["agent_name": "llm-opt"])
        strayFolderName.removeValue(forKey: "folder_id")
        XCTAssertThrowsError(try GuestInvite.parse("herdrup://guest-invite#\(Self.encodePayload(strayFolderName))", now: Self.now)) {
            XCTAssertEqual($0 as? GuestInvite.Failure, .malformed("folder_name"))
        }

        // Control chars / whitespace / oversized folder_id or folder_name
        for (key, value) in [
            ("folder_id", ""),
            ("folder_id", "   "),
            ("folder_id", "bad\nid"),
            ("folder_id", String(repeating: "x", count: 129)),
            ("folder_name", ""),
            ("folder_name", "  \t "),
            ("folder_name", "bad\u{0000}name"),
            ("folder_name", String(repeating: "y", count: 129)),
        ] {
            let link = "herdrup://guest-invite#\(Self.encodePayload(Self.folderFields(overriding: [key: value])))"
            XCTAssertThrowsError(try GuestInvite.parse(link, now: Self.now), "\(key)=\(value)") {
                XCTAssertEqual($0 as? GuestInvite.Failure, .malformed(key), "\(key)=\(value)")
            }
        }
    }

    /// Deterministic seeded property/fuzz test (250 randomized valid & malformed boundary inputs)
    /// asserting that `GuestInvite.parse` never crashes, round-trips every valid single-agent and
    /// folder invite identically, and rejects every malformed combination fail-closed.
    func testSeededPropertyFuzzFolderAndSingleAgentInvites250Cases() throws {
        var rng = SplitMix64(seed: 0xF01D_E854_2026_1211)
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_ .:/")
        func randString(len: Int, includeControl: Bool = false) -> String {
            var chars: [Character] = []
            chars.reserveCapacity(len)
            for i in 0..<len {
                if includeControl && i == len / 2 {
                    chars.append("\u{0007}")
                } else {
                    chars.append(alphabet[Int(rng.next() % UInt64(alphabet.count))])
                }
            }
            return String(chars)
        }

        var validCount = 0
        var rejectedCount = 0

        for step in 0..<250 {
            let mode = step % 5
            switch mode {
            case 0:
                // Valid folder invite (with or without folder_name, various lengths up to 128)
                let idLen = 1 + Int(rng.next() % 64)
                let folderID = "f" + randString(len: idLen - 1).trimmingCharacters(in: .whitespaces)
                let hasName = rng.next() % 2 == 0
                var fields = Self.folderFields(overriding: ["folder_id": folderID])
                if hasName {
                    let nameLen = 1 + Int(rng.next() % 120)
                    fields["folder_name"] = "N" + randString(len: nameLen - 1)
                } else {
                    fields.removeValue(forKey: "folder_name")
                }
                let link = "https://guest.herdrup.app/i/\(Self.encodePayload(fields))"
                let parsed = try GuestInvite.parse(link, now: Self.now)
                XCTAssertTrue(parsed.isFolder)
                XCTAssertNil(parsed.agentName)
                XCTAssertEqual(parsed.folderID, folderID)
                XCTAssertEqual(try GuestInvite.parse(parsed.appLink.absoluteString, now: Self.now), parsed)
                validCount += 1

            case 1:
                // Valid single-agent invite
                let nameLen = 1 + Int(rng.next() % 120)
                let agentName = "A" + randString(len: nameLen - 1)
                var fields = Self.folderFields(overriding: ["agent_name": agentName])
                fields.removeValue(forKey: "folder_id")
                fields.removeValue(forKey: "folder_name")
                let parsed = try GuestInvite.parse("herdrup://guest-invite#\(Self.encodePayload(fields))", now: Self.now)
                XCTAssertFalse(parsed.isFolder)
                XCTAssertEqual(parsed.agentName, agentName)
                XCTAssertNil(parsed.folderID)
                XCTAssertEqual(try GuestInvite.parse(parsed.webLink.absoluteString, now: Self.now), parsed)
                validCount += 1

            case 2:
                // Malformed: conflicting or missing target fields
                var fields = Self.folderFields()
                let sub = Int(rng.next() % 3)
                if sub == 0 {
                    fields["agent_name"] = "both-present"
                } else if sub == 1 {
                    fields.removeValue(forKey: "folder_id")
                    fields.removeValue(forKey: "folder_name")
                } else {
                    fields.removeValue(forKey: "folder_id")
                    fields["agent_name"] = "ok"
                    fields["folder_name"] = "stray"
                }
                XCTAssertThrowsError(try GuestInvite.parse("herdrup://guest-invite#\(Self.encodePayload(fields))", now: Self.now))
                rejectedCount += 1

            case 3:
                // Malformed: control chars, empty, or over-length folder_id / folder_name
                let badValue: String
                switch Int(rng.next() % 3) {
                case 0: badValue = randString(len: 10, includeControl: true)
                case 1: badValue = String(repeating: " ", count: 1 + Int(rng.next() % 8))
                default: badValue = "Z" + randString(len: 129 + Int(rng.next() % 32))
                }
                let field = rng.next() % 2 == 0 ? "folder_id" : "folder_name"
                let fields = Self.folderFields(overriding: [field: badValue])
                XCTAssertThrowsError(try GuestInvite.parse("herdrup://guest-invite#\(Self.encodePayload(fields))", now: Self.now))
                rejectedCount += 1

            default:
                // Arbitrary fuzz / truncated / corrupted URLs and payloads
                let raw = randString(len: Int(rng.next() % 180))
                let prefix = ["", "herdrup://guest-invite#", "https://guest.herdrup.app/i/", "https://guest.herdrup.app/i#"][Int(rng.next() % 4)]
                XCTAssertThrowsError(try GuestInvite.parse(prefix + raw, now: Self.now))
                rejectedCount += 1
            }
        }

        XCTAssertEqual(validCount, 100)
        XCTAssertEqual(rejectedCount, 150)
    }

    // MARK: - Guest session hello, agent.list, live updates, ContentCache & AccountShares

    func testFolderHelloAcceptAndReturningHandshakeAndAgentList() async throws {
        let host = FakeHost()
        let identity = GuestIdentity(privateKey: .init())
        let invite = GuestInvite(
            relay: host.endpoint.relay,
            hostID: host.hostID,
            hostPublicKey: host.endpoint.hostPublicKey,
            inviteID: Base64URL.encode(Data(repeating: 0x33, count: 16)),
            secret: Base64URL.encode(Data(repeating: 0x44, count: 32)),
            machineLabel: "Jerry's Mac Studio",
            ownerName: "Jerry",
            agentName: nil,
            guestName: "plotarmordev",
            expires: Self.now.addingTimeInterval(3600),
            acceptsAccount: true,
            folderID: "f-backend",
            folderName: "Backend")

        host.reply = [
            "ok": true,
            "guest_id": "Z3Vlc3QtZm9sZGVyLTAwMQ",
            "name": "plotarmordev",
            "machine_label": "Jerry's Mac Studio",
            "owner_name": "Jerry",
            "agent": ["name": NSNull(), "target": ""],
            "features": ["gram": true, "push": true, "multi_request": true, "folder": true],
            "folder": ["id": "f-backend", "name": "Backend", "deleted": false],
        ]

        let access = try await GuestSession.accept(
            invite, identity: identity, device: "iPhone", bindToAccount: true,
            statements: StaticStatementSource(host: host.hostID), now: Self.now,
            connector: host.connector())

        XCTAssertTrue(access.isFolder)
        XCTAssertEqual(access.folderID, "f-backend")
        XCTAssertEqual(access.folderName, "Backend")
        XCTAssertFalse(access.folderDeleted)
        XCTAssertEqual(access.agentTarget, "")
        XCTAssertEqual(access.agentName, "")
        XCTAssertEqual(access.displayTitle, "Backend")
        XCTAssertTrue(access.accountBound)

        // Persisted JSON round-trip preserves folder metadata cleanly.
        let decodedAccess = try JSONDecoder().decode(GuestAccess.self, from: JSONEncoder().encode(access))
        XCTAssertEqual(decodedAccess, access)

        // Returning handshake + live agent.list with multiple folder members, rename, and deletion.
        let observed = LockedBox<(features: GuestFeatures?, folder: GuestFolderInfo?)>((nil, nil))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("folder-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ContentCache(root: dir)
        let scope = cache.scope(folderShare: access.id)

        let transport = access.transport(
            identity: identity,
            statements: StaticStatementSource(host: host.hostID),
            connector: host.connector(),
            onFeatures: { f in observed.withLock { $0.features = f } },
            onFolderInfo: { folder in observed.withLock { $0.folder = folder } })
        let client = HerdrClient(transport: transport, contentCache: scope)

        // 1. Live members listed with renamed folder name (single-line NDJSON reply)
        let listLine1 = #"{"id":"1","result":{"type":"agent_list","agents":[{"terminal_id":"t-api","pane_id":"w1:p1","name":"api","agent":"omp","agent_status":"idle","guest_running":true},{"terminal_id":"t-worker","pane_id":"w1:p2","name":"worker","agent":"claude","agent_status":"working","guest_running":false}],"folder":{"id":"f-backend","name":"Core Backend","deleted":false}}}"#
        host.serve = { _ in [Data((listLine1 + "\n").utf8)] }

        let listing1 = try await client.agentListing()
        cache.flush()

        XCTAssertEqual(observed.value.features, GuestFeatures(gram: true, push: true, folder: true))
        XCTAssertEqual(observed.value.folder, GuestFolderInfo(id: "f-backend", name: "Backend", deleted: false))
        XCTAssertEqual(listing1.agents.compactMap(\.name), ["api", "worker"])
        XCTAssertEqual(listing1.folder, GuestFolderInfo(id: "f-backend", name: "Core Backend", deleted: false))

        // Cache stores all folder members and prohibits owner gram head.
        XCTAssertEqual(scope.agents()?.agents.compactMap(\.name), ["api", "worker"])
        XCTAssertEqual(scope.agents()?.folder?.name, "Core Backend")
        scope.storeTerminalText("api screen", pane: "t-api")
        scope.storeTerminalText("worker screen", pane: "t-worker")
        cache.flush()
        XCTAssertEqual(scope.terminalText(pane: "t-api"), "api screen")
        XCTAssertEqual(scope.terminalText(pane: "t-worker"), "worker screen")
        scope.recordGramHead(#"{"id":"g","result":{"messages":[]}}"#)
        cache.flush()
        XCTAssertNil(scope.gramHead(), "folder share cache must never store owner gram head")

        // withFolder updates name; forFolderMember targets a specific member while retaining folder metadata.
        let folder1 = try XCTUnwrap(listing1.folder)
        let renamedAccess = try XCTUnwrap(access.withFolder(folder1))
        XCTAssertEqual(renamedAccess.folderName, "Core Backend")
        let memberAccess = renamedAccess.forFolderMember(GuestFolderMember(agent: listing1.agents[0]))
        XCTAssertTrue(memberAccess.isFolder)
        XCTAssertEqual(memberAccess.agentTarget, "t-api")
        XCTAssertEqual(memberAccess.agentName, "api")
        XCTAssertEqual(memberAccess.composerPlaceholder, "Message api as plotarmordev")

        // 2. Folder deleted state (single-line NDJSON reply)
        let listLine2 = #"{"id":"2","result":{"type":"agent_list","agents":[],"folder":{"id":"f-backend","name":"Core Backend","deleted":true}}}"#
        host.serve = { _ in [Data((listLine2 + "\n").utf8)] }
        client.noteAgentListChanged()
        let listing2 = try await client.agentListing()
        XCTAssertTrue(listing2.agents.isEmpty)
        let folder2 = try XCTUnwrap(listing2.folder)
        XCTAssertTrue(folder2.deleted)
        let deletedAccess = try XCTUnwrap(renamedAccess.withFolder(folder2))
        XCTAssertTrue(deletedAccess.folderDeleted)
    }

    func testAccountSharesSyncRoundTripForFolderShare() async throws {
        let host = FakeHost()
        let guestID = Base64URL.encode(Data(repeating: 0x55, count: 16))
        let folderAccess = GuestAccess(
            guestID: guestID,
            guestName: "Nike",
            machineLabel: "Studio",
            ownerName: "Jerry",
            agentName: "",
            agentTarget: "",
            endpoint: host.endpoint,
            acceptedAt: Self.now,
            accountBound: true,
            folderID: "f-backend",
            folderName: "Backend",
            folderDeleted: false)

        // SyncShare builds strictly allowlisted fields and passes SyncChange.upsert validation.
        let syncShare = SyncShare(folderAccess)
        XCTAssertEqual(syncShare.agentName, "Backend")
        let key = SyncKey.share(folderAccess)
        let change = try SyncChange.upsert(key, .share(syncShare))
        XCTAssertEqual(change.key, key)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: try SyncBody.share(syncShare).jsonData()) as? [String: Any])
        XCTAssertEqual(encoded["folder_id"] as? String, "f-backend")
        XCTAssertEqual(encoded["folder_name"] as? String, "Backend")
        let decodedShare = try JSONDecoder().decode(SyncShare.self, from: try SyncBody.share(syncShare).jsonData())
        XCTAssertEqual(decodedShare, syncShare)

        // On a second device, AccountShare recognizes the unopened synced folder share immediately
        // from folder_id/folder_name, and GuestSession.open promotes it to a full folder GuestAccess.
        let accountShare = try XCTUnwrap(AccountShare(decodedShare))
        XCTAssertTrue(accountShare.isFolder)
        XCTAssertEqual(accountShare.folderID, "f-backend")
        XCTAssertEqual(accountShare.folderName, "Backend")
        XCTAssertEqual(accountShare.displayTitle, "Backend")

        host.reply = [
            "ok": true,
            "guest_id": guestID,
            "name": "Nike",
            "machine_label": "Studio",
            "owner_name": "Jerry",
            "agent": ["name": NSNull(), "target": ""],
            "features": ["gram": true, "push": true, "folder": true],
            "folder": ["id": "f-backend", "name": "Backend", "deleted": false],
        ]
        let opened = try await GuestSession.open(
            accountShare,
            identity: GuestIdentity(privateKey: .init()),
            device: "iPad",
            statements: StaticStatementSource(host: host.hostID),
            now: Self.now,
            connector: host.connector())

        XCTAssertTrue(opened.isFolder)
        XCTAssertEqual(opened.folderID, "f-backend")
        XCTAssertEqual(opened.folderName, "Backend")
        XCTAssertFalse(opened.folderDeleted)
        XCTAssertTrue(opened.accountBound)
    }

    func testFolderGramMessageToAndPushRouteAndRecipientLabels() throws {
        // Outgoing folder Gram carries `to` naming the specific member agent.
        let json = #"""
        {"id":"gm-1","direction":"owner_to_agent","from":"plotarmordev","to":"api",
         "text":"status?","created_unix_ms":1000,"read":true}
        """#
        let msg = try JSONDecoder().decode(GuestGramMessage.self, from: Data(json.utf8))
        XCTAssertEqual(msg.to, "api")
        XCTAssertEqual(msg.gramMessage(agent: "Backend").to, "api",
                       "outgoing folder Gram must preserve the target member name instead of the folder title")

        // Push notification for a folder member carries folder_id, target, agent_name.
        let userInfo: [AnyHashable: Any] = [
            "herdr_guest": [
                "host_id": "h1",
                "guest_id": "g-f1",
                "kind": "status",
                "folder_id": "f-backend",
                "target": "t-api",
                "agent_name": "api",
            ]
        ]
        let route = try XCTUnwrap(GuestPushRoute(userInfo: userInfo))
        XCTAssertEqual(route.folderID, "f-backend")
        XCTAssertEqual(route.target, "t-api")
        XCTAssertEqual(route.agentName, "api")

        // Recipient labels use folder displayTitle and disambiguate collisions cleanly.
        let ep1 = RelayEndpoint(relay: URL(string: "https://guest.herdrup.app")!, hostID: "AAAAAAAAAAAAAAAAAAAAAA", hostPublicKey: Data(repeating: 1, count: 32))
        let f1 = GuestAccess(guestID: "g1", guestName: "bob", machineLabel: "Studio", ownerName: "Jerry",
                             agentName: "", agentTarget: "", endpoint: ep1, acceptedAt: Self.now,
                             folderID: "f-one", folderName: "Backend")
        let f2 = GuestAccess(guestID: "g2", guestName: "bob", machineLabel: "Studio", ownerName: "Jerry",
                             agentName: "", agentTarget: "", endpoint: ep1, acceptedAt: Self.now,
                             folderID: "f-two", folderName: "Backend")
        let labels = GuestAccess.recipientLabels([f1, f2])
        XCTAssertNotEqual(labels[f1.id], labels[f2.id])
        XCTAssertTrue(labels[f1.id]?.contains("f-one") == true)
        XCTAssertTrue(labels[f2.id]?.contains("f-two") == true)
    }

    // MARK: - Helpers

    private struct SplitMix64 {
        private var state: UInt64
        init(seed: UInt64) { self.state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T
        init(_ value: T) { _value = value }
        var value: T { lock.withLock { _value } }
        func withLock(_ body: (inout T) -> Void) { lock.withLock { body(&_value) } }
    }

    private struct StaticStatementSource: GuestStatementSource {
        let host: String
        func statement(for host: String) async throws -> StatementCache.Statement {
            StatementCache.Statement(host: host,
                                     jws: "eyJhbGciOiJFZERTQSJ9.eyJzdWIiOiJhY2N0In0.sig",
                                     expires: Date().addingTimeInterval(3600))
        }
    }
}
