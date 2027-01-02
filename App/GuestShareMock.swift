#if DEBUG
import Foundation
import HerdrKit
import SwiftUI

/// The owner's guest-access screens over canned daemon answers (`HERDR_SCREENSHOT_MOCK=share`
/// for the pane and its share sheet, `sharedaccess` for Settings). The guest store is stateful
/// for the whole process, so a UI test sees its own invite, revoke, device removal or cancel
/// land.
///
/// Launch environment:
/// - `HERDR_MOCK_OWNER_NAME`: preset "Your name"; `-` clears it to exercise the first-share ask.
/// - `HERDR_MOCK_GUEST_INVITE=1`: start with one pending invite (for "sam").
/// - `HERDR_MOCK_SAVED_PEER_GUEST=1`: the agent-less saved machine mcb-air holds guest `sam`.
/// - `HERDR_MOCK_MACHINE_STATUS`: `fail-once` fails the first `machine.status`; `unsupported`
///   and `unknown-method` refuse each one, as a herdr from before that method does.
/// - `HERDR_MOCK_NO_PEERS=1`: neither agents nor the directory name a second machine.
/// - `HERDR_MOCK_GUEST_LIST_FORBIDDEN=1`: guest.list on the coordinator refuses the request.
/// - `HERDR_MOCK_AUDIT_FAIL=1`: the connected machine's `guest.audit` fails.
/// - `HERDR_MOCK_GOES_DOWN=1`: the connected machine drops at the first `guest.revoke`: that
///   call and every later one fails, so the reload after an action fails too.
/// - `HERDR_MOCK_ACCOUNT_PEOPLE=1`: the connected machine holds, instead of plotarmordev,
///   Nike (account-bound: llm-opt and orgstudio, on her iPhone, MacBook and a browser she
///   added today) and sam (a plain share on one iPhone), as in the account-shares design.
/// - `HERDR_MOCK_FOLDER_SHARE=1`: the daemon offers folder sharing (`guest_folder_share`,
///   with `agent_groups`): its Research folder holds llm-opt and bench, plotarmordev also
///   holds Research next to llm-opt, and an invite made for a folder carries a folder grant.
/// - `HERDR_MOCK_SHARE_LINKS`: `1` signs in, so a new link works in AI apps too, and lists
///   those AI apps: with `HERDR_MOCK_ACCOUNT_PEOPLE` Nike's Claude (shared by link) and a
///   ChatGPT that only has sam's name; with `HERDR_MOCK_GUEST_INVITE` the AI app half of sam's
///   link. `stop-fails-once` also makes the first AI app stopped fail. Unset: signed out, so
///   links are for the browser only.
/// - `HERDR_MOCK_STILL=1`: llm-opt reads idle instead of working. The WORKING pill pulses
///   forever, which holds XCUITest's wait-for-idle for a minute per action; only the
///   screenshot capture keeps the design's WORKING state.
enum GuestShareMock {
    static let machineLabel = "Jerry's Mac Studio"
    static var noPeers: Bool { UITestConfig.environment["HERDR_MOCK_NO_PEERS"] == "1" }
    static let peerAlias = "2cc0ffe3a0753cafcf28f46a7bb29351"
    /// A saved machine that is federated but runs no agents right now, so nothing in
    /// `agent.list` names it; only `machine.status` does.
    static let savedPeerAlias = "5b7e1d20c4a94f3e8d6b0a1c2e3f4a5b"

    static var agentStatus: String { UITestConfig.environment["HERDR_MOCK_STILL"] == "1" ? "idle" : "working" }

    /// `HERDR_MOCK_FOLDER_SHARE=1`, and the folder it shares.
    static var folderShare: Bool { UITestConfig.environment["HERDR_MOCK_FOLDER_SHARE"] == "1" }
    static let folderID = "research"
    static let folderName = "Research"
    static let folderMembers = ["llm-opt", "bench"]

    static var agent: AgentInfo {
        decodeAgent(
            #"{"pane_id":"w1:p1","terminal_id":"t-llm","name":"llm-opt","agent":"omp","agent_status":"\#(agentStatus)","cwd":"/Users/jerry/repos"}"#)
    }

    /// A federated agent, so Settings reads a second guest store through the coordinator.
    static let peerAgent: AgentInfo = decodeAgent(
        #"{"pane_id":"2cc0ffe3a0753cafcf28f46a7bb29351/w1:p2","terminal_id":"2cc0ffe3a0753cafcf28f46a7bb29351/t-voice","name":"2cc0ffe3a0753cafcf28f46a7bb29351/voice","machine_id":"2cc0ffe3a0753cafcf28f46a7bb29351","machine_label":"pi-burj","agent":"claude","agent_status":"idle","cwd":"/home/pi/voice"}"#)

    private static func decodeAgent(_ json: String) -> AgentInfo {
        // The fixture is a literal; a decode failure is a programming error in this file.
        try! JSONDecoder().decode(AgentInfo.self, from: Data(json.utf8))
    }

    /// Applies the launch environment to the app's own storage, once per configuration
    /// (`UITestConfig.cached`): at launch, and again after a reused app's reset.
    @MainActor static func prepare() {
        UITestConfig.cached {
            switch UITestConfig.environment["HERDR_MOCK_OWNER_NAME"] {
            case "-"?: UserDefaults.standard.removeObject(forKey: GuestOwnerName.storageKey)
            case let name?: UserDefaults.standard.set(name, forKey: GuestOwnerName.storageKey)
            case nil: break
            }
        }
    }

    @MainActor
    static func paneView() -> some View {
        prepare()
        return NavigationStack {
            TerminalPaneContent(client: HerdrClient(transport: GuestShareMockTransport()),
                                paneID: agent.paneID, title: "llm-opt", agent: agent)
        }
        .environment(\.guestMachineLabel, machineLabel)
    }

    @MainActor
    static func settingsView() -> some View {
        prepare()
        return SettingsView(mode: .owner(HerdrClient(transport: GuestShareMockTransport())),
                            agents: noPeers ? [agent] : [agent, peerAgent], host: "studio.tail-scale.ts.net")
            .environment(\.guestMachineLabel, machineLabel)
    }

    /// The home shell (sidebar, sections) on the same mock daemon, for what only the shell
    /// draws over Settings → Shared: the floating sidebar's Show sidebar button.
    @MainActor
    static func homeView() -> some View {
        prepare()
        return TerminalHomeView(client: HerdrClient(transport: GuestShareMockTransport()), onDisconnect: {},
                                host: "studio.tail-scale.ts.net", onTrustHostKey: { _ in false })
            .environment(\.guestMachineLabel, machineLabel)
    }
}

/// The guest stores the mock daemons keep, one per machine (`""` is the connected machine):
/// the local machine starts with plotarmordev on llm-opt and three log lines; pi-burj (an
/// agent-derived peer) starts empty; mcb-air, a saved machine with NO agents, holds `sam`
/// when `HERDR_MOCK_SAVED_PEER_GUEST=1`.
final class GuestShareMockStore: @unchecked Sendable {
    /// One store per configuration (`UITestConfig.cached`): a reused app's next test starts
    /// from the stores as written, with its own `HERDR_MOCK_AUDIT_FAIL`/`GOES_DOWN`.
    static var shared: GuestShareMockStore { UITestConfig.cached { GuestShareMockStore() } }

    private struct Machine {
        var guests: [[String: Any]] = []
        var invites: [[String: Any]] = []
        var audit: [[String: Any]] = []
    }

    private let lock = NSLock()
    private var machines: [String: Machine] = [:]
    private var inviteSeq = 0
    /// `HERDR_MOCK_AUDIT_FAIL=1`: the connected machine's `guest.audit` fails.
    private let auditFails = UITestConfig.environment["HERDR_MOCK_AUDIT_FAIL"] == "1"
    /// `HERDR_MOCK_GOES_DOWN=1`, and whether the connected machine has dropped.
    private let goesDown = UITestConfig.environment["HERDR_MOCK_GOES_DOWN"] == "1"
    private var down = false
    /// `HERDR_MOCK_MACHINE_STATUS`; nil once `fail-once` has failed.
    private var machineStatusFault = UITestConfig.environment["HERDR_MOCK_MACHINE_STATUS"]

    private static let fingerprint = "SHA256:9f3a·e71c·04bd·c21e"
    private static let grant: [String: Any] = ["terminal_id": "t-llm", "agent_name": "llm-opt",
                                               "agent_session": ["source": "hook", "agent": "omp", "kind": "session_id", "value": "s1"]]
    /// `HERDR_MOCK_FOLDER_SHARE=1`: a dynamic folder grant, as herdr's `guest.list` overlays
    /// it with the folder's live name and members. It has no agent session.
    private static let folderGrant: [String: Any] = [
        "folder_id": GuestShareMock.folderID, "folder_name": GuestShareMock.folderName,
        "folder_members": GuestShareMock.folderMembers, "folder_deleted": false,
    ]

    private init() {
        let env = UITestConfig.environment
        let now = Date()
        let nowMs = Self.ms(now)
        // Today's 11:40 / 11:42 / 11:44, as in the design, so the log reads like it.
        func today(_ hour: Int, _ minute: Int) -> UInt64 {
            let date = Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: now) ?? now
            return Self.ms(date)
        }
        var local = Machine()
        local.guests = [[
            "guest_id": "g-plot", "name": "plotarmordev", "fingerprint": Self.fingerprint,
            "device": "iPhone", "grant": Self.grant, "created_ms": today(11, 40),
            "last_seen_ms": nowMs - 2 * 60 * 1000, "revoked": false,
        ]]
        local.audit = [
            Self.entry(today(11, 44), "upload", extra: ["file": ["name": "prompt-set-v2.jsonl", "size": 49_152, "sha256": "5e1f"]]),
            Self.entry(today(11, 42), "prompt", extra: ["text": "can you rerun the TensorFold bench against our Q5 build and send me the table?"]),
            Self.entry(today(11, 40), "accepted"),
        ]
        if env["HERDR_MOCK_ACCOUNT_PEOPLE"] == "1" {
            let people = Self.accountPeople(nowMs: nowMs)
            local.guests = people.guests
            local.audit = people.audit
        }
        if GuestShareMock.folderShare {
            // The same device as plotarmordev's llm-opt share, so one person holds both.
            local.guests.append([
                "guest_id": "g-plot-research", "name": "plotarmordev", "fingerprint": Self.fingerprint,
                "device": "iPhone", "grant": Self.folderGrant, "created_ms": today(11, 41),
                "last_seen_ms": nowMs - 2 * 60 * 1000, "revoked": false,
            ])
        }
        if env["HERDR_MOCK_GUEST_INVITE"] == "1" {
            local.invites.append(Self.invite(id: "inv-sam", name: "sam", createdMs: nowMs - 60_000))
        }
        machines[""] = local
        machines[GuestShareMock.peerAlias] = Machine()
        var saved = Machine()
        if env["HERDR_MOCK_SAVED_PEER_GUEST"] == "1" {
            saved.guests = [[
                "guest_id": "g-sam", "name": "sam", "fingerprint": "SHA256:51c0·2ab9·7e04·d3f8",
                "device": "iPad", "grant": ["terminal_id": "t-notes", "agent_name": "notes"],
                "created_ms": nowMs - 3_600_000, "last_seen_ms": NSNull(), "revoked": false,
            ]]
        }
        machines[GuestShareMock.savedPeerAlias] = saved
    }

    private static func ms(_ date: Date) -> UInt64 { UInt64(date.timeIntervalSince1970 * 1000) }

    private static func entry(_ ts: UInt64, _ event: String, guestID: String = "g-plot",
                              name: String = "plotarmordev", fingerprint: String = GuestShareMockStore.fingerprint,
                              extra: [String: Any] = [:]) -> [String: Any] {
        var e: [String: Any] = ["ts_ms": ts, "guest_id": guestID, "name": name,
                                "fingerprint": fingerprint, "event": event, "pane": "w1:p1"]
        e.merge(extra) { _, new in new }
        return e
    }

    /// `HERDR_MOCK_ACCOUNT_PEOPLE=1`: the account-shares design's people, as herdr's
    /// `guest.list` and `guest.audit` give them. Nike accepted llm-opt on her iPhone and
    /// orgstudio on her MacBook; each device opened the other share since, and the browser
    /// only llm-opt's, so removing the browser touches one share and the MacBook both. Her
    /// iPhone's own last use comes from orgstudio's share, where it is an added device: herdr
    /// keeps none for the device that accepted.
    private static func accountPeople(nowMs: UInt64) -> (guests: [[String: Any]], audit: [[String: Any]]) {
        let day: UInt64 = 24 * 3600 * 1000
        let hour: UInt64 = 3600 * 1000
        let iPhone = "SHA256:4b1d·90ce·7a2f·e613"
        let macBook = "SHA256:8c55·d2e0·31ab·f4c7"
        let browser = "SHA256:1c07·88ae·5f02·b3d9"
        let sam = "SHA256:51c0·2ab9·7e04·d3f8"
        let browserAdded = nowMs - 20 * 60 * 1000
        let orgstudio: [String: Any] = ["terminal_id": "t-org", "agent_name": "orgstudio",
                                        "agent_session": ["source": "hook", "agent": "claude", "kind": "session_id", "value": "s2"]]
        func device(_ fingerprint: String, _ name: String, added: UInt64, seen: UInt64) -> [String: Any] {
            ["fingerprint": fingerprint, "device": name, "added_ms": added, "last_seen_ms": seen, "removed": false]
        }
        let guests: [[String: Any]] = [
            ["guest_id": "g-nike-llm", "name": "Nike", "fingerprint": iPhone, "device": "iPhone", "grant": grant,
             "created_ms": nowMs - 2 * day, "last_seen_ms": nowMs - 30_000, "revoked": false, "share_gram": true,
             "account_bound": true, "person": "acct-nike", "devices": [
                device(macBook, "MacBook", added: nowMs - 2 * day + hour, seen: nowMs - 2 * hour),
                device(browser, "Browser (Chrome on macOS)", added: browserAdded, seen: browserAdded),
             ]],
            ["guest_id": "g-nike-org", "name": "Nike", "fingerprint": macBook, "device": "MacBook", "grant": orgstudio,
             "created_ms": nowMs - day, "last_seen_ms": nowMs - 30_000, "revoked": false, "share_gram": false,
             "account_bound": true, "person": "acct-nike", "devices": [
                device(iPhone, "iPhone", added: nowMs - day + hour, seen: nowMs - 30_000),
             ]],
            ["guest_id": "g-sam", "name": "sam", "fingerprint": sam, "device": "iPhone", "grant": grant,
             "created_ms": nowMs - day, "last_seen_ms": nowMs - 2 * hour, "revoked": false, "share_gram": false,
             "account_bound": false, "person": sam, "devices": [] as [[String: Any]]],
        ]
        let audit = [
            entry(browserAdded, "device_added", guestID: "g-nike-llm", name: "Nike", fingerprint: browser,
                  extra: ["text": "Browser (Chrome on macOS)"]),
            entry(nowMs - 28 * 60 * 1000, "prompt", guestID: "g-nike-llm", name: "Nike", fingerprint: iPhone,
                  extra: ["text": "can you rerun the deploy script against staging?"]),
            entry(nowMs - day, "accepted", guestID: "g-nike-org", name: "Nike", fingerprint: macBook),
            entry(nowMs - day, "accepted", guestID: "g-sam", name: "sam", fingerprint: sam),
        ]
        return (guests, audit)
    }

    private static func invite(id: String, name: String, createdMs: UInt64, shareGram: Bool = false,
                               grant: [String: Any] = GuestShareMockStore.grant, ttlSecs: UInt64 = 24 * 3600) -> [String: Any] {
        ["invite_id": id, "name": name, "grant": grant, "owner_name": "Jerry",
         "machine_label": GuestShareMock.machineLabel, "created_ms": createdMs,
         "expires_ms": createdMs + ttlSecs * 1000, "used_by": NSNull(), "share_gram": shareGram]
    }

    /// The error line this `machine.status` gets, or nil when it answers.
    func machineStatusError() -> String? {
        lock.withLock {
            switch machineStatusFault {
            case "fail-once":
                machineStatusFault = nil
                return #"{"id":"mock","error":{"code":"transport_error","message":"connection refused"}}"#
            case "unsupported":
                return #"{"id":"mock","error":{"code":"invalid_request","message":"unknown variant `machine.status`"}}"#
            case "unknown-method":
                return #"{"id":"mock","error":{"code":"unknown_method","message":"machine.status"}}"#
            default:
                return nil
            }
        }
    }

    func answer(method: String, params: [String: Any]) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let key = params["machine"] as? String ?? ""
        // The coordinator refuses a machine it has no saved profile for.
        guard var machine = machines[key] else {
            return ["error": ["code": "machine_not_found", "message": "no saved machine \(key)"]]
        }
        defer { machines[key] = machine }
        if goesDown && key.isEmpty && method == "guest.revoke" { down = true }
        if down && key.isEmpty {
            return ["error": ["code": "transport_error", "message": "connection refused"]]
        }
        switch method {
        case "guest.list":
            if key.isEmpty && UITestConfig.environment["HERDR_MOCK_GUEST_LIST_FORBIDDEN"] == "1" {
                return ["error": ["code": "forbidden", "message": "owner required"]]
            }
            return ["type": "guest_list", "guests": machine.guests, "invites": machine.invites,
                    "link": ["state": key.isEmpty ? "up" : "off", "last_error": NSNull()]]
        case "guest.audit":
            if auditFails && key.isEmpty {
                return ["error": ["code": "internal", "message": "audit.jsonl is unreadable"]]
            }
            return ["type": "guest_audit", "entries": machine.audit]
        case "guest.invite.create":
            let name = params["name"] as? String ?? ""
            guard GuestName.isValid(name) else {
                return ["error": ["code": "guest_invalid_name", "message": "invalid guest name"]]
            }
            // A folder invite (`folder_id`, `HERDR_MOCK_FOLDER_SHARE=1`) grants the folder, not
            // llm-opt, and may carry its own `ttl_secs`.
            let folderID = params["folder_id"] as? String
            if let folderID, !(GuestShareMock.folderShare && folderID == GuestShareMock.folderID) {
                return ["error": ["code": "folder_not_found", "message": "no folder \(folderID)"]]
            }
            inviteSeq += 1
            let invite = Self.invite(id: "inv-\(inviteSeq)", name: name, createdMs: Self.ms(Date()),
                                     shareGram: params["share_gram"] as? Bool ?? false,
                                     grant: folderID == nil ? Self.grant : Self.folderGrant,
                                     ttlSecs: (params["ttl_secs"] as? NSNumber)?.uint64Value ?? 24 * 3600)
            machine.invites.append(invite)
            let subject = folderID.map { #""folder_id":"\#($0)""# } ?? #""agent_name":"llm-opt""#
            let payload = Base64URLMock.encode(#"{"v":1,"invite_id":"inv-\#(inviteSeq)","guest_name":"\#(name)",\#(subject)}"#)
            // An older daemon's '#' web link, which the invite sheet shares in the path form.
            return ["type": "guest_invite", "invite": invite,
                    "url": "herdrup://guest-invite#\(payload)",
                    "web_url": "https://guest.herdrup.app/i/\(payload)"]
        case "guest.update":
            guard let id = params["guest_id"] as? String,
                  let index = machine.guests.firstIndex(where: { $0["guest_id"] as? String == id }),
                  let share = params["share_gram"] as? Bool else {
                return ["error": ["code": "guest_not_found", "message": "no such guest"]]
            }
            machine.guests[index]["share_gram"] = share
            return ["type": "ok"]
        case "guest.revoke":
            if let id = params["guest_id"] as? String,
               let index = machine.guests.firstIndex(where: { $0["guest_id"] as? String == id }) {
                revokeGuest(at: index, in: &machine)
                return ["type": "guest_revoked", "guest_id": id, "closed_streams": 1]
            }
            if let id = params["invite_id"] as? String,
               let index = machine.invites.firstIndex(where: { $0["invite_id"] as? String == id }) {
                machine.invites.remove(at: index)
                return ["type": "guest_revoked", "invite_id": id, "closed_streams": 0]
            }
            // herdr's person: the account when account-bound, else the device's fingerprint.
            if let person = params["person"] as? String {
                let indices = machine.guests.indices.filter {
                    (machine.guests[$0]["person"] as? String ?? machine.guests[$0]["fingerprint"] as? String) == person
                }
                if !indices.isEmpty {
                    for index in indices where machine.guests[index]["revoked"] as? Bool != true {
                        revokeGuest(at: index, in: &machine)
                    }
                    return ["type": "guest_revoked", "person": person, "closed_streams": indices.count]
                }
            }
            return ["error": ["code": "guest_not_found", "message": "no guest, invite or person with that id"]]
        case "guest.remove_device":
            guard let id = params["guest_id"] as? String, let fingerprint = params["fingerprint"] as? String,
                  let index = machine.guests.firstIndex(where: {
                      $0["guest_id"] as? String == id && $0["revoked"] as? Bool != true
                  }) else {
                return ["error": ["code": "guest_not_found", "message": "no active guest with that id"]]
            }
            var guest = machine.guests[index]
            guard guest["account_bound"] as? Bool == true else {
                return ["error": ["code": "guest_not_account_bound",
                                  "message": "this share is bound to one device; revoke the guest instead"]]
            }
            var devices = guest["devices"] as? [[String: Any]] ?? []
            if let known = devices.firstIndex(where: { $0["fingerprint"] as? String == fingerprint }) {
                devices[known]["removed"] = true
            } else if guest["fingerprint"] as? String == fingerprint {
                // As herdr does: the accepting device goes as a removed entry of its own.
                devices.append(["fingerprint": fingerprint, "device": guest["device"] ?? "",
                                "added_ms": guest["created_ms"] ?? 0, "last_seen_ms": NSNull(), "removed": true])
            } else {
                return ["error": ["code": "guest_device_not_found", "message": "this guest has no device with that fingerprint"]]
            }
            guest["devices"] = devices
            machine.guests[index] = guest
            machine.audit.insert(Self.entry(Self.ms(Date()), "device_removed", guestID: id,
                                            name: guest["name"] as? String ?? "", fingerprint: fingerprint), at: 0)
            return ["type": "guest_device_removed", "guest": guest, "closed_streams": 0]
        default:
            return [:]
        }
    }

    private func revokeGuest(at index: Int, in machine: inout Machine) {
        machine.guests[index]["revoked"] = true
        let guest = machine.guests[index]
        machine.audit.insert(Self.entry(Self.ms(Date()), "revoked", guestID: guest["guest_id"] as? String ?? "",
                                        name: guest["name"] as? String ?? "",
                                        fingerprint: guest["fingerprint"] as? String ?? Self.fingerprint), at: 0)
    }
}

/// base64url without padding, for the fixture's fake invite payload.
private enum Base64URLMock {
    static func encode(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Answers `guest.*` from the store, `agent.list` with the share fixtures, and `pane.stream`
/// with llm-opt's screen; under `HERDR_MOCK_FOLDER_SHARE=1` also `ping` (folder sharing) and
/// `agent.groups.get` (the Research folder). Everything else falls through to the shared
/// screenshot mock.
struct GuestShareMockTransport: HerdrTransport {
    private let base = MockTransport()

    func roundTrip(_ requestLine: String) async throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any],
              let method = object["method"] as? String else {
            return try await base.roundTrip(requestLine)
        }
        if method == "agent.list" { return Self.agentList }
        if method == "machine.status" {
            if let error = GuestShareMockStore.shared.machineStatusError() { return error }
            if GuestShareMock.noPeers {
                return #"{"id":"mock","result":{"type":"machine_status","machines":{}}}"#
            }
            return Self.machineStatus
        }
        if GuestShareMock.folderShare, method == "ping" { return Self.folderSharePong }
        if GuestShareMock.folderShare, method == "agent.groups.get" { return Self.folderGroups }
        guard method.hasPrefix("guest.") else { return try await base.roundTrip(requestLine) }
        let params = object["params"] as? [String: Any] ?? [:]
        let answer = GuestShareMockStore.shared.answer(method: method, params: params)
        let envelope: [String: Any] = answer["error"] != nil
            ? ["id": "mock", "error": answer["error"]!]
            : ["id": "mock", "result": answer]
        let data = try JSONSerialization.data(withJSONObject: envelope)
        return String(decoding: data, as: UTF8.self)
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        guard requestLine.contains("pane.stream") else { return base.stream(requestLine) }
        return AsyncThrowingStream { continuation in
            continuation.yield(MockWireFixtures.paneStreamAck)
            continuation.yield(Self.resetFrame)
            // Stay open like a live stream; an ended one reads as a drop and reconnects.
            let pings = Task {
                var seq: UInt64 = 1
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    guard !Task.isCancelled else { break }
                    continuation.yield(MockTransport.paneStreamPing(seq: seq, epoch: 7))
                    seq += 1
                }
            }
            continuation.onTermination = { _ in pings.cancel() }
        }
    }

    /// Both peers are saved machines; only pi-burj runs an agent.
    private static let machineStatus = #"""
    {"id":"mock","result":{"type":"machine_status","machines":{
      "2cc0ffe3a0753cafcf28f46a7bb29351":{"profile_id":"2cc0ffe3a0753cafcf28f46a7bb29351","display_label":"pi-burj","saved_state":"coordinated","federation_configured":true,"stale":false},
      "5b7e1d20c4a94f3e8d6b0a1c2e3f4a5b":{"profile_id":"5b7e1d20c4a94f3e8d6b0a1c2e3f4a5b","display_label":"mcb-air","saved_state":"coordinated","federation_configured":true,"stale":false}
    }}}
    """#

    /// A daemon that shares folders: `agent_groups` draws the folders, `guest_folder_share`
    /// offers Share folder… on a folder's long-press.
    private static let folderSharePong =
        #"{"id":"mock","result":{"type":"pong","version":"0.9.5","protocol":22,"capabilities":{"agent_groups":true,"guest_folder_share":true}}}"#

    private static let folderGroups = #"""
    {"id":"mock","result":{"type":"agent_groups","revision":1,"folders":[
      {"id":"\#(GuestShareMock.folderID)","name":"\#(GuestShareMock.folderName)","order":0,"members":["llm-opt","bench"]}
    ],"stars":[]}}
    """#

    /// bench, Research's second member, runs only under `HERDR_MOCK_FOLDER_SHARE=1`.
    private static var benchAgent: String {
        GuestShareMock.folderShare
            ? #"{"pane_id":"w1:p2","terminal_id":"t-bench","name":"bench","agent":"claude","agent_status":"idle","cwd":"/Users/jerry/repos/bench"},"#
            : ""
    }

    private static var agentList: String { #"""
    {"id":"mock","result":{"type":"agent_list","agents":[
      {"pane_id":"w1:p1","terminal_id":"t-llm","name":"llm-opt","agent":"omp","agent_status":"\#(GuestShareMock.agentStatus)","cwd":"/Users/jerry/repos"},\#(benchAgent)
      {"pane_id":"2cc0ffe3a0753cafcf28f46a7bb29351/w1:p2","terminal_id":"2cc0ffe3a0753cafcf28f46a7bb29351/t-voice","name":"2cc0ffe3a0753cafcf28f46a7bb29351/voice","machine_id":"2cc0ffe3a0753cafcf28f46a7bb29351","machine_label":"pi-burj","agent":"claude","agent_status":"idle","cwd":"/home/pi/voice"}
    ]}}
    """# }

    /// llm-opt's screen from the design: the guest's labelled prompt, then the agent at work.
    private static var resetFrame: String {
        let dim = "\u{1B}[38;5;60m", violet = "\u{1B}[1;38;2;183;168;255m", blue = "\u{1B}[38;2;91;155;232m"
        let bold = "\u{1B}[1m", green = "\u{1B}[38;2;95;179;127m", reset = "\u{1B}[0m"
        let body = [
            "\(dim)~/repos/llm-opt\(reset)",
            "",
            "\(bold)❯ \(reset)\(violet)plotarmordev (via HerdrUp):\(reset) can you rerun the TensorFold bench",
            "  against our Q5 build and send me the table?",
            "",
            "\(blue)●\(reset) Reading bench/tensorfold.sh",
            "\(blue)●\(reset) Running bench/tensorfold.sh --q5 …",
            "    decode   \(bold)41.2 tok/s\(reset)  \(green)(+36%)\(reset)",
            "    prefill  \(bold)1,180 tok/s\(reset)",
            "\(blue)●\(reset) Writing results/tensorfold-q5.md",
        ].joined(separator: "\r\n")
        // Hide the cursor, as the agent's TUI does while it works. A visible cursor blinks
        // forever (SwiftTerm's caret is a repeating animation), so the app never goes idle and
        // every XCUITest action waits out its 60 s idle timeout, which is what pushed the CI
        // iPhone round past its budget. The `scroll` mock hides it for the same reason.
        let b64 = Data(("\u{1B}[2J\u{1B}[H" + body + "\r\n\u{1B}[?25l").utf8).base64EncodedString()
        return #"{"stream":"pane.bytes","frame":"reset","seq":0,"epoch":7,"cols":80,"rows":24,"data_b64":"\#(b64)"}"#
    }
}
#endif
