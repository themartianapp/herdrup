import Foundation

/// Self-contained offline demo transport backed purely by in-memory invented sample data.
///
/// Mirrors Herdrup Desktop's `ConnectDemo` (`app/desk_demo.go`): never touches the network,
/// saved hosts, Keychain, caches, push registration, or Gram storage. Available in release
/// builds so anyone can try the app before connecting a computer.
public final class DemoTransport: HerdrTransport, @unchecked Sendable {
    public static let hostLabel = "Demo workspace"
    public static let docsPaneID = "demo:p1"
    public static let apiPaneID = "demo:p2"
    public static let mobilePaneID = "demo:p3"
    public static let buildPaneID = "demo:p4"
    public static let questionID = "demo-q1"
    public static let questionText = "How should I format the changelog?"
    public static let questionOptions = [
        "Short bullet summary",
        "Detailed by component",
        "Keep existing draft",
    ]

    private struct State {
        var answeredOption: String?
        var dismissed = false
        var entries: [String: [[String: Any]]]
        var revision: [String: Int] = [:]
        var ptySeq: [String: UInt64] = [:]
        var ptySubs: [UUID: (pane: String, continuation: AsyncThrowingStream<String, Error>.Continuation)] = [:]
        var eventSubs: [UUID: AsyncThrowingStream<String, Error>.Continuation] = [:]

        var settled: Bool { answeredOption != nil || dismissed }
    }

    private let lock = NSLock()
    private var state: State

    public init(now: Date = Date()) {
        let nowMs = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        let docsEntries: [[String: Any]] = [
            [
                "kind": "user", "id": "du1", "ts_ms": nowMs - 90_000,
                "author": "owner",
                "text": "Draft the release notes for v1.4.0 and highlight the mobile updates.",
            ],
            [
                "kind": "step", "id": "ds1", "ts_ms": nowMs - 82_000,
                "tool": "read", "intent": "Reading changelog draft",
                "detail": "docs/CHANGELOG.md", "status": "ok",
            ],
            [
                "kind": "reply", "id": "dr1", "ts_ms": nowMs - 70_000, "final": true,
                "text": """
                ## Sample release notes

                This is **offline demo data** — no live server or model is connected.

                | Area | Highlight |
                |---|---|
                | Mobile | Live agent chat and terminal over SSH |
                | Alerts | Tap a notification to open the right chat |
                | Pairing | Scan a QR code to link a machine |

                ```sh
                herdr pair
                ```
                """,
            ],
            [
                "kind": "ask", "id": Self.questionID, "ts_ms": nowMs - 65_000,
                "questions": [[
                    "question": Self.questionText,
                    "multi": false,
                    "options": Self.questionOptions,
                    "recommended": 0,
                ]],
            ],
        ]
        let apiEntries: [[String: Any]] = [
            [
                "kind": "user", "id": "au1", "ts_ms": nowMs - 140_000,
                "author": "owner",
                "text": "Run the API integration tests and summarize any slow cases.",
            ],
            [
                "kind": "step", "id": "as1", "ts_ms": nowMs - 125_000,
                "tool": "bash", "intent": "Running sample test suite",
                "detail": "swift test --filter APITests", "status": "ok",
            ],
            [
                "kind": "reply", "id": "ar1", "ts_ms": nowMs - 110_000, "final": true,
                "text": "All 24 sample checks passed in `1.8s`.\n\n- Auth middleware: `12ms`\n- Stream reconnect: `140ms`\n- Rate limiter: `85ms`\n\n*(Sample data in offline demo mode.)*",
            ],
            ["kind": "turn_end", "id": "ae1", "ts_ms": nowMs - 109_000, "status": "done"],
        ]
        let mobileEntries: [[String: Any]] = [
            [
                "kind": "user", "id": "mu1", "ts_ms": nowMs - 300_000,
                "author": "owner",
                "text": "Tighten the spacing on the phone empty state.",
            ],
            [
                "kind": "reply", "id": "mr1", "ts_ms": nowMs - 260_000, "final": true,
                "text": "Updated padding and verified the layout at `360x780` and `412x915`.\n\n*(Sample data in offline demo mode.)*",
            ],
            ["kind": "turn_end", "id": "me1", "ts_ms": nowMs - 259_000, "status": "done"],
        ]
        let buildEntries: [[String: Any]] = [
            [
                "kind": "user", "id": "bu1", "ts_ms": nowMs - 600_000,
                "author": "owner",
                "text": "Check the release checksums.",
            ],
            [
                "kind": "reply", "id": "br1", "ts_ms": nowMs - 580_000, "final": true,
                "text": "All sample artifacts matched `SHA256SUMS`. Ready for the next task.\n\n*(Sample data in offline demo mode.)*",
            ],
            ["kind": "turn_end", "id": "be1", "ts_ms": nowMs - 579_000, "status": "done"],
        ]
        self.state = State(entries: [
            Self.docsPaneID: docsEntries,
            Self.apiPaneID: apiEntries,
            Self.mobilePaneID: mobileEntries,
            Self.buildPaneID: buildEntries,
        ], revision: [
            Self.docsPaneID: 1,
            Self.apiPaneID: 1,
            Self.mobilePaneID: 1,
            Self.buildPaneID: 1,
        ])
    }

    public func roundTrip(_ requestLine: String) async throws -> String {
        let req = Self.parseRequest(requestLine)
        let id = req["id"] as? String ?? "demo"
        let method = req["method"] as? String ?? ""
        let params = req["params"] as? [String: Any] ?? [:]

        switch method {
        case "ping":
            return Self.encodeResult(id: id, result: [
                "type": "pong",
                "version": "demo",
                "protocol": 22,
                "capabilities": [
                    "events_v2": true,
                    "agent_transcript": true,
                    "agent_prompt": true,
                    "agent_answer": true,
                    "ask_dismiss": true,
                    "pane_send_bracketed_text": true,
                ],
            ])

        case "agent.list":
            let agents = withLock { self.agentsLocked() }
            return Self.encodeResult(id: id, result: [
                "type": "agent_list",
                "agents": agents,
            ])

        case "agent.get":
            let target = params["target"] as? String ?? ""
            let agent = withLock { self.agentLocked(for: target) }
            guard let agent else {
                return Self.encodeError(id: id, code: "not_found", message: "unknown demo agent")
            }
            return Self.encodeResult(id: id, result: [
                "type": "agent_info",
                "agent": agent,
            ])

        case "agent.transcript":
            return handleTranscript(id: id, params: params)

        case "agent.answer":
            return handleAnswer(id: id, params: params)

        case "agent.dismiss_ask":
            return handleDismissAsk(id: id, params: params)

        case "agent.prompt":
            return handlePrompt(id: id, params: params)

        case "pane.send_text", "pane.send_bracketed_text":
            let pane = params["pane_id"] as? String ?? ""
            let text = params["text"] as? String ?? ""
            echoPTY(pane: pane, text: text)
            return Self.encodeResult(id: id, result: ["type": "ok"])

        case "pane.send_keys":
            let pane = params["pane_id"] as? String ?? ""
            if let keys = params["keys"] as? [String], keys.contains("Enter") {
                echoPTY(pane: pane, text: "\r")
            }
            return Self.encodeResult(id: id, result: ["type": "ok"])

        case "pane.set_pty_size", "pane.resize":
            let pane = params["pane_id"] as? String ?? ""
            let cols = params["cols"] as? Int ?? 80
            let rows = params["rows"] as? Int ?? 24
            emitPTYResize(pane: pane, cols: cols, rows: rows)
            return Self.encodeResult(id: id, result: [
                "type": "pane_pty_size",
                "pane_id": pane,
                "cols": cols,
                "rows": rows,
                "locked": true,
            ])

        case "gram.list":
            return Self.encodeResult(id: id, result: [
                "type": "gram_list",
                "messages": [] as [[String: Any]],
                "has_more": false,
                "unread_count": 0,
            ])

        default:
            return Self.encodeError(id: id, code: "unknown_method", message: method)
        }
    }

    public func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        let req = Self.parseRequest(requestLine)
        let id = req["id"] as? String ?? "demo"
        let method = req["method"] as? String ?? ""
        let params = req["params"] as? [String: Any] ?? [:]

        switch method {
        case "events.subscribe":
            return AsyncThrowingStream { continuation in
                let subID = UUID()
                let ack = Self.encodeResult(id: id, result: [
                    "type": "subscription_started",
                    "subscription_id": "demo",
                    "subscriptions": 1,
                ])
                continuation.yield(ack)
                self.withLock { self.state.eventSubs[subID] = continuation }
                let heartbeats = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 20_000_000_000)
                        guard !Task.isCancelled else { break }
                        let ts = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
                        let hb = Self.encodeJSON(["control": "heartbeat", "ts_ms": ts])
                        continuation.yield(hb)
                    }
                }
                continuation.onTermination = { [weak self] _ in
                    heartbeats.cancel()
                    self?.withLock { _ = self?.state.eventSubs.removeValue(forKey: subID) }
                }
            }

        case "pane.stream":
            let pane = params["pane_id"] as? String ?? Self.docsPaneID
            return AsyncThrowingStream { continuation in
                let subID = UUID()
                let seq = self.withLock { () -> UInt64 in
                    let current = self.state.ptySeq[pane] ?? 0
                    self.state.ptySubs[subID] = (pane: pane, continuation: continuation)
                    return current
                }
                let ack = Self.encodeResult(id: id, result: [
                    "type": "stream_started",
                    "pane_id": pane,
                    "base_seq": seq,
                    "epoch": 1,
                    "cols": 80,
                    "rows": 24,
                    "resync": false,
                ])
                let seed = "\u{1b}[2J\u{1b}[H\u{1b}[1mherdrup offline demo terminal\u{1b}[0m\r\nNo server is connected — typed input is echoed locally.\r\n$ "
                let reset = Self.encodeJSON([
                    "stream": "pane.bytes",
                    "frame": "reset",
                    "seq": seq,
                    "epoch": 1,
                    "cols": 80,
                    "rows": 24,
                    "data_b64": Data(seed.utf8).base64EncodedString(),
                ])
                continuation.yield(ack)
                continuation.yield(reset)
                let pings = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 20_000_000_000)
                        guard !Task.isCancelled else { break }
                        let currentSeq = self.withLock { self.state.ptySeq[pane] ?? seq }
                        let ping = Self.encodeJSON([
                            "stream": "pane.bytes",
                            "frame": "ping",
                            "seq": currentSeq,
                            "epoch": 1,
                        ])
                        continuation.yield(ping)
                    }
                }
                continuation.onTermination = { [weak self] _ in
                    pings.cancel()
                    self?.withLock { _ = self?.state.ptySubs.removeValue(forKey: subID) }
                }
            }

        default:
            return AsyncThrowingStream { continuation in
                continuation.yield(Self.encodeError(id: id, code: "unknown_method", message: method))
                continuation.finish()
            }
        }
    }

    // MARK: - Handlers

    private func handleTranscript(id: String, params: [String: Any]) -> String {
        let target = params["target"] as? String ?? ""
        let after = params["after"] as? String
        let before = params["before"] as? String
        return withLock {
            guard let pane = Self.resolvePaneID(target), let allEntries = state.entries[pane] else {
                return Self.encodeError(id: id, code: "transcript_unsupported", message: "unknown demo agent")
            }
            let rev = state.revision[pane] ?? 1
            let slice: [[String: Any]]
            if before != nil || after == "\(rev)" {
                slice = []
            } else {
                slice = allEntries
            }

            var page: [String: Any] = [
                "type": "agent_transcript",
                "agent": Self.agentName(for: pane),
                "pane_id": pane,
                "session_id": "demo-\(pane)",
                "entries": slice,
                "before": NSNull(),
                "after": "\(rev)",
                "working": NSNull(),
                "pending_ask": NSNull(),
            ]
            if pane == Self.docsPaneID && !state.settled {
                page["pending_ask"] = [
                    "id": Self.questionID,
                    "answerable": true,
                    "dismissable": true,
                    "questions": [[
                        "question": Self.questionText,
                        "multi": false,
                        "options": Self.questionOptions,
                        "recommended": 0,
                    ]],
                ]
            } else if pane == Self.apiPaneID {
                page["working"] = [
                    "intent": "Running sample checks",
                    "tool": "bash",
                    "since_ms": UInt64(max(0, Date().timeIntervalSince1970 * 1000)),
                ]
            }
            return Self.encodeResult(id: id, result: page)
        }
    }

    private func handleAnswer(id: String, params: [String: Any]) -> String {
        let target = params["target"] as? String ?? ""
        let askID = params["ask_id"] as? String ?? ""
        let option = params["option"] as? String ?? ""

        enum Outcome {
            case accepted([AsyncThrowingStream<String, Error>.Continuation])
            case notPending
            case invalidOption
        }

        let outcome: Outcome = withLock {
            guard Self.resolvePaneID(target) == Self.docsPaneID, askID == Self.questionID, !state.settled else {
                return .notPending
            }
            guard Self.questionOptions.contains(option) else {
                return .invalidOption
            }
            state.answeredOption = option
            let nowMs = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
            var entries = state.entries[Self.docsPaneID] ?? []
            if let idx = entries.firstIndex(where: { ($0["id"] as? String) == Self.questionID }) {
                entries[idx]["answer"] = [option]
            } else {
                entries.append([
                    "kind": "ask", "id": Self.questionID, "ts_ms": nowMs,
                    "questions": [[
                        "question": Self.questionText,
                        "multi": false,
                        "options": Self.questionOptions,
                        "recommended": 0,
                    ]],
                    "answer": [option],
                ])
            }
            entries.append([
                "kind": "reply", "id": "dr-answered", "ts_ms": nowMs + 1, "final": true,
                "text": "Got it — using **\(option)** for the sample changelog. *(Offline demo mode.)*",
            ])
            entries.append([
                "kind": "turn_end", "id": "de-answered", "ts_ms": nowMs + 2, "status": "done",
            ])
            state.entries[Self.docsPaneID] = entries
            state.revision[Self.docsPaneID, default: 1] += 1
            return .accepted(Array(state.eventSubs.values))
        }

        switch outcome {
        case .notPending:
            return Self.encodeError(id: id, code: "ask_not_pending", message: "The question is no longer pending")
        case .invalidOption:
            return Self.encodeError(id: id, code: "selection_mismatch", message: "Not one of the options")
        case .accepted(let subs):
            notifyBoard(subs)
            return Self.encodeResult(id: id, result: [
                "type": "agent_answer",
                "status": "answered",
                "ask_id": Self.questionID,
                "option": option,
                "pane_id": Self.docsPaneID,
            ])
        }
    }

    private func handleDismissAsk(id: String, params: [String: Any]) -> String {
        let target = params["target"] as? String ?? ""
        let askID = params["ask_id"] as? String ?? ""
        var accepted = false
        let subs: [AsyncThrowingStream<String, Error>.Continuation] = withLock {
            guard Self.resolvePaneID(target) == Self.docsPaneID, askID == Self.questionID, !state.settled else {
                return []
            }
            accepted = true
            state.dismissed = true
            let nowMs = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
            var entries = state.entries[Self.docsPaneID] ?? []
            if let idx = entries.firstIndex(where: { ($0["id"] as? String) == Self.questionID }) {
                entries[idx]["form_status"] = "cancelled"
            } else {
                entries.append([
                    "kind": "ask", "id": Self.questionID, "ts_ms": nowMs,
                    "form_status": "cancelled",
                    "questions": [[
                        "question": Self.questionText,
                        "multi": false,
                        "options": Self.questionOptions,
                        "recommended": 0,
                    ]],
                ])
            }
            state.entries[Self.docsPaneID] = entries
            state.revision[Self.docsPaneID, default: 1] += 1
            return Array(state.eventSubs.values)
        }
        guard accepted else {
            return Self.encodeError(id: id, code: "ask_not_pending", message: "The question is no longer pending")
        }
        notifyBoard(subs)
        return Self.encodeResult(id: id, result: [
            "type": "ask_dismissed",
            "dismissed": true,
        ])
    }

    private func handlePrompt(id: String, params: [String: Any]) -> String {
        let target = params["target"] as? String ?? ""
        let rawText = params["text"] as? String ?? ""
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        return withLock {
            guard let pane = Self.resolvePaneID(target) else {
                return Self.encodeError(id: id, code: "not_found", message: "unknown demo agent")
            }
            var entries = state.entries[pane] ?? []
            let n = entries.count + 1
            let nowMs = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
            entries.append([
                "kind": "user", "id": "du-\(n)", "ts_ms": nowMs,
                "author": "owner", "text": text,
            ])
            entries.append([
                "kind": "reply", "id": "dr-\(n)", "ts_ms": nowMs + 1, "final": true,
                "text": "Offline demo reply: your message was received locally. Connect a computer running `herdr` to talk to live agents.",
            ])
            entries.append([
                "kind": "turn_end", "id": "de-\(n)", "ts_ms": nowMs + 2, "status": "done",
            ])
            state.entries[pane] = entries
            state.revision[pane, default: 1] += 1
            return Self.encodeResult(id: id, result: [
                "type": "agent_prompted",
                "delivery": "submitted",
                "agent": agentLocked(for: pane) ?? ["pane_id": pane, "agent": "omp", "agent_status": "done"],
            ])
        }
    }

    // MARK: - Helpers

    private func agentsLocked() -> [[String: Any]] {
        let docsStatus = state.settled ? "done" : "blocked"
        let docsTitle = state.settled ? "release notes updated" : "choose changelog style"
        return [
            [
                "pane_id": Self.docsPaneID,
                "terminal_id": "dt1",
                "workspace_id": "demo",
                "tab_id": "demo:t1",
                "focused": true,
                "revision": state.settled ? 5 : 4,
                "name": "docs-writer",
                "agent": "omp",
                "agent_status": docsStatus,
                "input_pending": !state.settled,
                "cwd": "/demo/docs",
                "terminal_title_stripped": docsTitle,
            ],
            [
                "pane_id": Self.apiPaneID,
                "terminal_id": "dt2",
                "workspace_id": "demo",
                "tab_id": "demo:t1",
                "focused": false,
                "revision": 7,
                "name": "api-server",
                "agent": "omp",
                "agent_status": "working",
                "cwd": "/demo/api",
                "terminal_title_stripped": "running sample checks",
            ],
            [
                "pane_id": Self.mobilePaneID,
                "terminal_id": "dt3",
                "workspace_id": "demo",
                "tab_id": "demo:t2",
                "focused": false,
                "revision": 11,
                "name": "mobile-ui",
                "agent": "omp",
                "agent_status": "done",
                "cwd": "/demo/mobile",
                "terminal_title_stripped": "updated empty state spacing",
            ],
            [
                "pane_id": Self.buildPaneID,
                "terminal_id": "dt4",
                "workspace_id": "demo",
                "tab_id": "demo:t2",
                "focused": false,
                "revision": 2,
                "name": "build-runner",
                "agent": "omp",
                "agent_status": "idle",
                "cwd": "/demo/release",
                "terminal_title_stripped": "ready",
            ],
        ]
    }

    private func agentLocked(for target: String) -> [String: Any]? {
        guard let pane = Self.resolvePaneID(target) else { return nil }
        return agentsLocked().first { ($0["pane_id"] as? String) == pane }
    }

    private static func resolvePaneID(_ target: String) -> String? {
        switch target {
        case docsPaneID, "docs-writer": return docsPaneID
        case apiPaneID, "api-server": return apiPaneID
        case mobilePaneID, "mobile-ui": return mobilePaneID
        case buildPaneID, "build-runner": return buildPaneID
        default: return nil
        }
    }

    private static func agentName(for pane: String) -> String {
        switch pane {
        case docsPaneID: return "docs-writer"
        case apiPaneID: return "api-server"
        case mobilePaneID: return "mobile-ui"
        case buildPaneID: return "build-runner"
        default: return pane
        }
    }

    private func echoPTY(pane: String, text: String) {
        let echoed = text
            .replacingOccurrences(of: "\r\n", with: "\r\n$ ")
            .replacingOccurrences(of: "\r", with: "\r\n$ ")
            .replacingOccurrences(of: "\n", with: "\r\n$ ")
        let (frame, subs): (String, [AsyncThrowingStream<String, Error>.Continuation]) = withLock {
            let nextSeq = (state.ptySeq[pane] ?? 0) + UInt64(echoed.utf8.count)
            state.ptySeq[pane] = nextSeq
            let payload = Self.encodeJSON([
                "stream": "pane.bytes",
                "frame": "data",
                "seq": nextSeq,
                "epoch": 1,
                "data_b64": Data(echoed.utf8).base64EncodedString(),
            ])
            let matching = state.ptySubs.values.filter { $0.pane == pane }.map(\.continuation)
            return (payload, matching)
        }
        for sub in subs { sub.yield(frame) }
    }

    private func emitPTYResize(pane: String, cols: Int, rows: Int) {
        let (frame, subs): (String, [AsyncThrowingStream<String, Error>.Continuation]) = withLock {
            let seq = state.ptySeq[pane] ?? 0
            let payload = Self.encodeJSON([
                "stream": "pane.bytes",
                "frame": "resize",
                "seq": seq,
                "epoch": 1,
                "cols": cols,
                "rows": rows,
            ])
            let matching = state.ptySubs.values.filter { $0.pane == pane }.map(\.continuation)
            return (payload, matching)
        }
        for sub in subs { sub.yield(frame) }
    }

    private func notifyBoard(_ subs: [AsyncThrowingStream<String, Error>.Continuation]) {
        guard !subs.isEmpty else { return }
        let line = Self.encodeJSON(["control": "lagged", "dropped": 0])
        for sub in subs { sub.yield(line) }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func parseRequest(_ line: String) -> [String: Any] {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return obj
    }

    private static func encodeResult(id: String, result: [String: Any]) -> String {
        encodeJSON(["id": id, "result": result])
    }

    private static func encodeError(id: String, code: String, message: String) -> String {
        encodeJSON(["id": id, "error": ["code": code, "message": message]])
    }

    private static func encodeJSON(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8)
        else { return "{}" }
        return str
    }
}
