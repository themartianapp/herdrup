#if DEBUG
import SwiftUI
import UIKit
import HerdrKit

/// A stand-in daemon for the home list's live status stream receipt
/// (`HERDR_SCREENSHOT_MOCK=liveevents` / `liveevents-legacy`).
///
/// It keeps its own roster, so `agent.list` always answers the current truth, and
/// counts every `agent.list` and `events.subscribe` it serves. The UI test reads
/// those counts off the harness overlay: a row that changes while the list count
/// stands still changed from a streamed event, and a count that climbs every 5 s
/// is the old poll.
@MainActor
final class LiveEventsDriver: ObservableObject {
    static let shared = LiveEventsDriver(
        eventsV2: ScreenshotMock.mode != .liveEventsLegacy,
        rosterLive: ScreenshotMock.mode == .rosterLive,
        rosterFolders: ScreenshotMock.mode == .rosterLive
            && ProcessInfo.processInfo.environment["HERDR_MOCK_ROSTER_FOLDERS"] == "1"
    )

    /// The `rosterlive` roster: 105 agents, the first 60 working, the rest idle.
    static let rosterLiveAgents = 105
    static let rosterLiveWorking = 60
    /// How many working agents the burst turns blocked, one event each.
    static let rosterLiveBurst = 50

    /// The foldered large-roster fixture (`HERDR_MOCK_ROSTER_FOLDERS=1`): ~80 agents
    /// shaped like the owner's list — 5 folders (lenscale 13, shrincs 3, crypto 4,
    /// herdrup 3, keephair 2), loose waiting/working agents, and ~64 idle agents.
    struct FolderedAgent {
        let paneID: String
        let name: String
        let initialStatus: String
        let title: String
    }

    static let folderedRoster: [FolderedAgent] = {
        var list: [FolderedAgent] = []
        func add(_ name: String, _ status: String, _ title: String) {
            let pane = String(format: "w1:p%03d", list.count)
            list.append(FolderedAgent(paneID: pane, name: name, initialStatus: status, title: title))
        }
        // Loose waiting (indices 0..2, all match "i")
        add("jarvis", "blocked", "triaging search hang")
        add("infra-ops", "blocked", "checking host disks")
        add("inbox-triage", "blocked", "reviewing alerts")
        // Loose working (indices 3..6)
        add("audit-worker", "working", "running audit pass")
        add("build-ci", "working", "compiling targets")
        add("swift-lint", "working", "linting swift files")
        add("metrics-pipe", "working", "shipping metrics")
        // lenscale folder (13 agents: 1 blocked, 2 working, 10 idle)
        add("lenscale-api", "blocked", "waiting on schema")
        add("lenscale-ci", "working", "running pipeline")
        add("lenscale-indexer", "working", "indexing chunks")
        for i in 0..<10 {
            add(String(format: "lenscale-idle-%02d", i), "idle", "standing by")
        }
        // shrincs folder (3 agents: 1 blocked, 1 working, 1 idle)
        add("shrincs-ios", "blocked", "reviewing ui diff")
        add("shrincs-api", "working", "serving requests")
        add("shrincs-web", "idle", "idle web worker")
        // crypto folder (4 agents: 1 working, 3 idle)
        add("crypto-signals", "working", "watching ticks")
        add("crypto-grid", "idle", "grid standby")
        add("crypto-feed", "idle", "feed standby")
        add("crypto-sim", "idle", "sim standby")
        // herdrup folder (3 agents: 1 blocked, 1 working, 1 idle)
        add("herdrup-ios", "blocked", "testing search fix")
        add("herdrup-ci", "working", "running mac shard")
        add("herdrup-docs", "idle", "docs idle")
        // keephair folder (2 agents: 1 working, 1 idle)
        add("keephair-ios", "working", "building preview")
        add("keephair-site", "idle", "site idle")
        // Loose idle (48 agents → 80 total, 64 idle total)
        for i in 0..<48 {
            add(String(format: "idle-worker-%02d", i), "idle", "idle task \(i)")
        }
        return list
    }()

    static let folderedGroupsDocument = AgentGroupsDocument(
        revision: 1,
        folders: [
            AgentFolder(id: "lenscale", name: "lenscale", order: 0,
                        members: ["lenscale-api", "lenscale-ci", "lenscale-indexer"]
                            + (0..<10).map { String(format: "lenscale-idle-%02d", $0) }),
            AgentFolder(id: "shrincs", name: "shrincs", order: 1,
                        members: ["shrincs-ios", "shrincs-api", "shrincs-web"]),
            AgentFolder(id: "crypto", name: "crypto", order: 2,
                        members: ["crypto-signals", "crypto-grid", "crypto-feed", "crypto-sim"]),
            AgentFolder(id: "herdrup", name: "herdrup", order: 3,
                        members: ["herdrup-ios", "herdrup-ci", "herdrup-docs"]),
            AgentFolder(id: "keephair", name: "keephair", order: 4,
                        members: ["keephair-ios", "keephair-site"]),
        ],
        stars: ["jarvis"]
    )

    /// Whether this daemon advertises `events_v2` (in `ping` and `agent.list`).
    let eventsV2: Bool
    /// The 105-agent roster (`rosterlive`) instead of the three-agent one.
    let rosterLive: Bool
    /// The ~80-agent foldered roster (`HERDR_MOCK_ROSTER_FOLDERS=1` on `rosterlive`).
    let rosterFolders: Bool
    @Published private(set) var agentListCalls = 0
    @Published private(set) var bgAgentListCalls = 0
    @Published private(set) var subscriptions = 0

    private var statuses: [String: String]
    private var continuation: AsyncThrowingStream<String, Error>.Continuation?
    private var streamGeneration = 0
    private var heartbeat: Task<Void, Never>?
    private var burst: Task<Void, Never>?
    private var seq: UInt64 = 100

    init(eventsV2: Bool, rosterLive: Bool = false, rosterFolders: Bool = false) {
        self.eventsV2 = eventsV2
        self.rosterLive = rosterLive
        self.rosterFolders = rosterFolders
        if rosterFolders {
            UserDefaults.standard.removeObject(forKey: AgentGroupsStore.openFoldersKey(host: ""))
            statuses = Dictionary(uniqueKeysWithValues: Self.folderedRoster.map { ($0.paneID, $0.initialStatus) })
        } else if rosterLive {
            statuses = Dictionary(uniqueKeysWithValues: (0..<Self.rosterLiveAgents).map {
                (Self.rosterLivePane($0), $0 < Self.rosterLiveWorking ? "working" : "idle")
            })
        } else {
            statuses = [
                "w1:p1": "working",
                "build/w1:p2": "working",
                "w1:p3": "idle",
            ]
        }
    }

    static func rosterLivePane(_ index: Int) -> String {
        String(format: "w1:p%03d", index)
    }

    /// Answers `ping` and `agent.list`; nil lets MockTransport's canned answers serve
    /// everything else.
    func answer(_ requestLine: String) -> String? {
        if requestLine.contains(#""method":"ping""#) {
            var caps = [#""live_handoff":true"#]
            if eventsV2 { caps.append(#""events_v2":true"#) }
            if rosterFolders { caps.append(#""agent_groups":true"#) }
            let capabilities = "{\(caps.joined(separator: ","))}"
            return #"{"id":"mock","result":{"type":"pong","version":"0.9.5","protocol":22,"capabilities":\#(capabilities)}}"#
        }
        if requestLine.contains(#""method":"agent.list""#) {
            agentListCalls += 1
            if RosterRenderCounts.inBackground { bgAgentListCalls += 1 }
            return agentList()
        }
        if rosterFolders, requestLine.contains(#""method":"agent.groups.get""#) {
            if let data = try? JSONEncoder().encode(Self.folderedGroupsDocument),
               var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                object["type"] = "agent_groups"
                if let resultData = try? JSONSerialization.data(withJSONObject: object),
                   let resultJSON = String(data: resultData, encoding: .utf8) {
                    return #"{"id":"mock","result":\#(resultJSON)}"#
                }
            }
        }
        return nil
    }

    /// The all-panes subscription. Acknowledges, then stays open (a live stream
    /// never ends by itself) with a heartbeat every 15 s like the daemon.
    nonisolated func stream() -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            Task { @MainActor in self.attach(continuation) }
        }
    }

    /// The federated row turns blocked, and the stream says so.
    func emitRemoteBlocked() {
        statuses["build/w1:p2"] = "blocked"
        seq += 1
        continuation?.yield(#"{"seq":\#(seq),"event":"pane.agent_status_changed","data":{"pane_id":"build/w1:p2","workspace_id":"build/w1","agent_status":"blocked","input_pending":true,"input_prompt_kind":"confirm","agent":"codex","turn":2,"turn_epoch":1}}"#)
    }

    /// The shape of the watchdog hang: `rosterLiveBurst` working agents turn blocked one
    /// by one, 20 ms apart, each with its own streamed event.
    func emitBurst() {
        burst?.cancel()
        burst = Task { [weak self] in
            for index in 0..<Self.rosterLiveBurst {
                guard let self, !Task.isCancelled else { return }
                let pane = Self.rosterLivePane(index)
                self.statuses[pane] = "blocked"
                self.seq += 1
                self.continuation?.yield(#"{"seq":\#(self.seq),"event":"pane.agent_status_changed","data":{"pane_id":"\#(pane)","workspace_id":"w1","agent_status":"blocked","input_pending":true,"input_prompt_kind":"confirm","agent":"codex","turn":2,"turn_epoch":1}}"#)
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    /// Background-exit watchdog shape: waits briefly so the caller can press Home, then
    /// updates statuses and emits streamed events while the app is backgrounded.
    func emitBackgroundBurst() {
        burst?.cancel()
        burst = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            for index in 0..<Self.rosterLiveBurst {
                guard let self, !Task.isCancelled else { return }
                let pane = Self.rosterLivePane(index)
                self.statuses[pane] = "blocked"
                self.seq += 1
                self.continuation?.yield(#"{"seq":\#(self.seq),"event":"pane.agent_status_changed","data":{"pane_id":"\#(pane)","workspace_id":"w1","agent_status":"blocked","input_pending":true,"input_prompt_kind":"confirm","agent":"codex","turn":2,"turn_epoch":1}}"#)
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
    }

    /// A local row turns blocked while the stream is behind: its event is among the
    /// ones the daemon dropped, so only the `lagged` reload can show it.
    func emitLagged() {
        statuses["w1:p1"] = "blocked"
        let first = seq + 1
        seq += 50
        continuation?.yield(#"{"control":"lagged","seq":\#(seq),"first_missed_seq":\#(first),"last_missed_seq":\#(seq)}"#)
    }

    /// The SSH channel drops.
    func dropStream() {
        heartbeat?.cancel()
        continuation?.finish()
        continuation = nil
    }

    private func attach(_ next: AsyncThrowingStream<String, Error>.Continuation) {
        subscriptions += 1
        streamGeneration += 1
        let generation = streamGeneration
        continuation?.finish()
        continuation = next
        next.onTermination = { _ in
            Task { @MainActor in self.detach(generation) }
        }
        next.yield(#"{"id":"herdrkit:events.subscribe:agent-status","result":{"type":"subscription_started"}}"#)
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, !Task.isCancelled else { return }
                self.continuation?.yield(#"{"control":"heartbeat","seq":\#(self.seq)}"#)
            }
        }
    }

    private func detach(_ generation: Int) {
        guard generation == streamGeneration else { return }
        heartbeat?.cancel()
        continuation = nil
    }

    private func agentList() -> String {
        func status(_ pane: String) -> String { statuses[pane] ?? "idle" }
        let origin = eventsV2 ? #","origin_capabilities":{"live_handoff":true,"events_v2":true}"# : ""
        if rosterFolders {
            let rows = Self.folderedRoster.map { entry in
                let st = status(entry.paneID)
                let pending = st == "blocked" ? #","input_pending":true"# : ""
                return #"{"pane_id":"\#(entry.paneID)","name":"\#(entry.name)","agent":"claude","agent_status":"\#(st)"\#(pending),"cwd":"/root/\#(entry.name)","terminal_title_stripped":"\#(entry.title)"}"#
            }
            return #"{"id":"mock","result":{"type":"agent_list","agents":[\#(rows.joined(separator: ","))]\#(origin)}}"#
        }
        if rosterLive {
            let rows = (0..<Self.rosterLiveAgents).map { index in
                let pane = Self.rosterLivePane(index)
                let name = String(format: "agent-%03d", index)
                return #"{"pane_id":"\#(pane)","name":"\#(name)","agent":"codex","agent_status":"\#(status(pane))","cwd":"/root/herdr","terminal_title_stripped":"task \#(index)"}"#
            }
            return #"{"id":"mock","result":{"type":"agent_list","agents":[\#(rows.joined(separator: ","))]\#(origin)}}"#
        }
        return #"""
        {"id":"mock","result":{"type":"agent_list","agents":[
          {"pane_id":"w1:p1","name":"lead","agent":"claude","agent_status":"\#(status("w1:p1"))","cwd":"/root/herdr","terminal_title_stripped":"wiring the relay"},
          {"pane_id":"build/w1:p2","name":"build/relay-check","agent":"codex","agent_status":"\#(status("build/w1:p2"))","machine_id":"build","machine_label":"build","reachability":"reachable","cwd":"/srv/relay","terminal_title_stripped":"cargo nextest"},
          {"pane_id":"w1:p3","name":"quiet","agent":"claude","agent_status":"\#(status("w1:p3"))","cwd":"/root/notes","terminal_title_stripped":"standing by"}
        ]\#(origin)}}
        """#
    }
}

/// The home list over `LiveEventsDriver`, with the controls and counters the
/// UI test drives. Nothing here animates, so XCUITest reaches idle.
///
/// The harness does not observe the driver: its counters are their own view, so a counter
/// changing never re-renders the home (whose render counts `rosterlive` measures).
struct LiveEventsHarness: View {
    let driver: LiveEventsDriver
    @State private var client: HerdrClient

    init(driver: LiveEventsDriver) {
        self.driver = driver
        _client = State(initialValue: HerdrClient(transport: MockTransport(liveEventsDriver: driver)))
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if driver.rosterLive {
                // Eager, so every row of the open sections is built and counted, not only
                // the ones a lazy stack has on screen.
                TerminalHomeView(client: client, onDisconnect: {}, onTrustHostKey: { _ in false },
                                 forceEagerAgentRosterStack: true,
                                 onAgentListDisplayedRosterChange: { _ in RosterRenderCounts.recordPublication() })
            } else {
                TerminalHomeView(client: client, onDisconnect: {}, onTrustHostKey: { _ in false })
            }
            VStack(alignment: .leading, spacing: 6) {
                LiveEventsCounters(driver: driver)
                if driver.rosterLive {
                    RosterRenderProbe()
                }
                HStack(spacing: 6) {
                    if driver.rosterLive {
                        control("burst", id: "live-emit-burst", action: driver.emitBurst)
                        control("bg-burst", id: "live-emit-bg-burst", action: driver.emitBackgroundBurst)
                    } else {
                        control("status", id: "live-emit-status", action: driver.emitRemoteBlocked)
                        control("lagged", id: "live-emit-lagged", action: driver.emitLagged)
                        control("drop", id: "live-drop-stream", action: driver.dropStream)
                    }
                }
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.white)
            .padding(8)
            .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
            .padding(.leading, 12)
            .padding(.bottom, 96)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            // Start counting on the next runloop turn after background entry so the
            // single scenePhase=.background unmount pass is not confused with steady-state
            // background invalidations (extra @State writes, 5 s polls, 1 Hz timers, bursts).
            DispatchQueue.main.async {
                if UIApplication.shared.applicationState == .background {
                    RosterRenderCounts.setBackground(true)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            RosterRenderCounts.setBackground(false)
        }
    }

    private func control(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .frame(minHeight: 32)
            .background(Color.white.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityIdentifier(id)
    }
}

/// The served `agent.list` and `events.subscribe` counts (`live-events-counters`).
private struct LiveEventsCounters: View {
    @ObservedObject var driver: LiveEventsDriver

    var body: some View {
        Text("list=\(driver.agentListCalls) bgList=\(driver.bgAgentListCalls) subscribe=\(driver.subscriptions)")
            .accessibilityIdentifier("live-events-counters")
    }
}

/// For the UI tests: how much of the roster redraws. Roster publications (the displayed
/// roster changing), agent row bodies, avatar bodies, mounted pane bodies, and quick-key
/// labels, so a test can hold a burst of live events or a background stay to a render
/// budget (`roster-render-counters`).
@MainActor
enum RosterRenderCounts {
    private(set) static var publications = 0
    private(set) static var rows = 0
    private(set) static var avatars = 0
    private(set) static var panes = 0
    private(set) static var home = 0
    private(set) static var folders = 0
    private(set) static var filters = 0
    private(set) static var quickKeys = 0
    private(set) static var inBackground = false
    private(set) static var bgPublications = 0
    private(set) static var bgPanes = 0
    private(set) static var bgHome = 0
    private(set) static var bgQuickKeys = 0

    static func setBackground(_ value: Bool) { inBackground = value }
    static func recordPublication() { publications += 1; if inBackground { bgPublications += 1 } }
    static func recordRow() { rows += 1 }
    static func recordAvatar() { avatars += 1 }
    static func recordPane() { panes += 1; if inBackground { bgPanes += 1 } }
    static func recordHome() { home += 1; if inBackground { bgHome += 1 } }
    static func recordFolder() { folders += 1 }
    static func recordFilter() { filters += 1 }
    static func recordQuickKey() { quickKeys += 1; if inBackground { bgQuickKeys += 1 } }

    static var summary: String {
        "pub=\(publications) rows=\(rows) avatars=\(avatars) panes=\(panes) home=\(home) folders=\(folders) filters=\(filters) quickKeys=\(quickKeys) bgPub=\(bgPublications) bgHome=\(bgHome) bgPanes=\(bgPanes) bgQuickKeys=\(bgQuickKeys)"
    }
}

/// The `roster-render-counters` probe: `RosterRenderCounts` as its text, polled. Its own view
/// and state, so the poll re-renders this probe alone, never the list whose rows it counts.
private struct RosterRenderProbe: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var summary = ""

    var body: some View {
        Text(summary)
            .accessibilityIdentifier("roster-render-counters")
            .task(id: scenePhase == .active) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    let next = RosterRenderCounts.summary
                    if next != summary { summary = next }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
    }
}
#endif
