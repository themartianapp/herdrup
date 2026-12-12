#if DEBUG
import Foundation
import HerdrKit

/// The folders mock daemon (`HERDR_SCREENSHOT_MOCK=folders`, herdrup#552): it advertises
/// `agent_groups` and keeps the owner's folders and stars in memory for the launch, the way the
/// herdr server answers `agent.groups.get` and `agent.groups.set`. `HERDR_MOCK_GROUPS=off` is
/// an older server: no capability, and `agent.groups.*` is an unknown method.
///
/// The roster is long enough to scroll the waiting rows away (the needs-you pill), with two
/// folders that each hold someone waiting:
/// - Enyo: enyo-review (waiting), enyo-efm (stopped), enyo (working), enyo-scout (idle)
/// - Herdr: herdr-ios (waiting), herdr-app (working)
/// and vetrina starred. Some agents wear a mascot (`mascots`), the way the owner's do, and the
/// rest their initial tile, so a folder picture shows both.
///
/// `HERDR_MOCK_BACKGROUND_WORK=1` also advertises `agent_background_work`, with running
/// background work (`backgroundWork`) on Enyo's working and idle members and Herdr's working one.
struct AgentFoldersMockTransport: HerdrTransport {
    private let base = MockTransport()

    static var advertisesGroups: Bool {
        ProcessInfo.processInfo.environment["HERDR_MOCK_GROUPS"] != "off"
    }

    static var advertisesBackgroundWork: Bool {
        ProcessInfo.processInfo.environment["HERDR_MOCK_BACKGROUND_WORK"] == "1"
    }

    /// `background_work` by name, under `HERDR_MOCK_BACKGROUND_WORK=1`: enyo-scout (idle) runs
    /// 1 subagent and 2 reviews; enyo and herdr-app (working) run work a folder does not count,
    /// since a working row already spins; enyo-efm reports all zeros.
    static let backgroundWork: [String: String] = [
        "enyo-scout": #"{"subagents":1,"reviews":2,"ci_checks":0}"#,
        "enyo": #"{"subagents":2,"reviews":0,"ci_checks":0}"#,
        "herdr-app": #"{"subagents":0,"reviews":0,"ci_checks":1}"#,
        "enyo-efm": #"{"subagents":0,"reviews":0,"ci_checks":0}"#,
    ]

    /// (pane id, name, status); a status of "stopped" is a pane that is gone.
    static let roster: [(String, String, String)] = [
        ("w1:p1", "jarvis", "blocked"),
        ("w1:p2", "vetrina", "blocked"),
        ("w1:p3", "enyo-review", "blocked"),
        ("w1:p4", "herdr-ios", "blocked"),
        ("w3:p1", "enyo-efm", "stopped"),
        ("w2:p1", "bank-qa", "working"),
        ("w2:p2", "huurjacht", "working"),
        ("w2:p3", "trend-scout", "working"),
        ("w2:p4", "aste-screener", "working"),
        ("w2:p5", "discovery", "working"),
        ("w2:p6", "clientloop", "working"),
        ("w2:p7", "deimos", "working"),
        ("w2:p8", "fleet-tools", "working"),
        ("w2:p9", "gram-relay", "working"),
        ("w2:p10", "omp-docs", "working"),
        ("w2:p11", "mcb-sync", "working"),
        ("w2:p12", "enyo", "working"),
        ("w2:p13", "herdr-app", "working"),
        ("w4:p1", "enyo-scout", "idle"),
        ("w4:p2", "vesta", "idle"),
    ]

    static let livePaneIDs = Set(roster.filter { $0.2 != "stopped" }.map { $0.0 })

    static let initialDocument = AgentGroupsDocument(
        revision: 3,
        folders: [
            AgentFolder(id: "enyo", name: "Enyo", order: 0,
                        members: ["enyo-review", "enyo-efm", "enyo", "enyo-scout"]),
            AgentFolder(id: "herdr", name: "Herdr", order: 1, members: ["herdr-ios", "herdr-app"]),
        ],
        stars: ["vetrina"]
    )

    /// The `avatar` an agent wears in `agent.list`, by name: enyo-review Bot, enyo Tri,
    /// enyo-scout Drop, herdr-app Cub. enyo-efm keeps its initial tile.
    static let mascots: [String: String] = [
        "enyo-review": "bot", "enyo": "tri", "enyo-scout": "drop", "herdr-app": "cub",
    ]

    static let agentList: String = {
        let agents = roster.map { pane, name, status in
            let wire = status == "stopped" ? "idle" : status
            let avatar = mascots[name].map { #","avatar":{"style":"mascot","mascot":"\#($0)","sha256":null,"updated_unix_ms":1723041000000}"# } ?? ""
            let work = advertisesBackgroundWork ? backgroundWork[name].map { #","background_work":\#($0)"# } ?? "" : ""
            return #"{"pane_id":"\#(pane)","name":"\#(name)"\#(avatar)\#(work),"agent":"claude","agent_status":"\#(wire)","cwd":"/root/\#(name)","terminal_title_stripped":"\#(status == "blocked" ? "asking to run tests" : "editing the build")"}"#
        }
        return #"{"id":"mock","result":{"type":"agent_list","agents":[\#(agents.joined(separator: ","))]}}"#
    }()

    /// This device's open folders start closed on every launch, so each test sees the same
    /// list, unless `HERDR_MOCK_KEEP_OPEN_FOLDERS=1` (a relaunch that checks they were kept).
    /// The mock home has no host key, so its open folders are kept under the empty one.
    static let prepared: Void = {
        guard ProcessInfo.processInfo.environment["HERDR_MOCK_KEEP_OPEN_FOLDERS"] != "1" else { return }
        UserDefaults.standard.removeObject(forKey: AgentGroupsStore.openFoldersKey(host: ""))
    }()

    func roundTrip(_ requestLine: String) async throws -> String {
        let request = (try? JSONSerialization.jsonObject(with: Data(requestLine.utf8))) as? [String: Any] ?? [:]
        let id = request["id"] as? String ?? "mock"
        switch request["method"] as? String {
        case "ping":
            var advertised: [String] = []
            if Self.advertisesGroups { advertised.append(#""agent_groups":true"#) }
            if Self.advertisesBackgroundWork { advertised.append(#""agent_background_work":true"#) }
            let capabilities = "{\(advertised.joined(separator: ","))}"
            return #"{"id":"\#(id)","result":{"type":"pong","version":"0.9.5","protocol":22,"capabilities":\#(capabilities)}}"#
        case "agent.list":
            return Self.agentList
        case "agent.groups.get", "agent.groups.set":
            guard Self.advertisesGroups else {
                return #"{"id":"\#(id)","error":{"code":"unknown_method","message":"unknown method"}}"#
            }
            let params = (request["params"] as? [String: Any]).flatMap {
                try? JSONSerialization.data(withJSONObject: $0)
            }
            return AgentFoldersMockServer.shared.answer(id: id, method: request["method"] as? String ?? "",
                                                        params: params)
        default:
            return try await base.roundTrip(requestLine)
        }
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> { base.stream(requestLine) }
}

/// The document, held for the launch. A set from a stale revision is refused with
/// `groups_conflict` and the current document, like the server.
final class AgentFoldersMockServer: @unchecked Sendable {
    static let shared = AgentFoldersMockServer()

    private let lock = NSLock()
    private var document = AgentFoldersMockTransport.initialDocument

    func answer(id: String, method: String, params: Data?) -> String {
        lock.lock()
        defer { lock.unlock() }
        if method == "agent.groups.set" {
            guard let params, let proposed = try? JSONDecoder().decode(AgentGroupsDocument.self, from: params) else {
                return #"{"id":"\#(id)","error":{"code":"invalid_groups","message":"malformed document"}}"#
            }
            guard proposed.revision == document.revision else {
                return #"{"id":"\#(id)","error":{"code":"groups_conflict","message":"stale revision","current":\#(Self.json(document))}}"#
            }
            document = proposed
            document.revision += 1
        }
        return #"{"id":"\#(id)","result":\#(Self.json(document, type: true))}"#
    }

    private static func json(_ document: AgentGroupsDocument, type: Bool = false) -> String {
        guard let data = try? JSONEncoder().encode(document),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return "{}" }
        if type { object["type"] = "agent_groups" }
        guard let out = try? JSONSerialization.data(withJSONObject: object) else { return "{}" }
        return String(decoding: out, as: UTF8.self)
    }
}
#endif
