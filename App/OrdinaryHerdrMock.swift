#if DEBUG
import Foundation
import HerdrKit

/// Mock ordinary `herdrdev/herdr` v0.9.5 host (`HERDR_SCREENSHOT_MOCK=ordinaryherdr`):
/// returns the exact wire response shapes recorded from the real `herdrdev/herdr` v0.9.5
/// release binary (with invented names, paths, and IDs). Rejects fork-only methods
/// (`pane.stream`, `agent.transcript`, `gram.list`, `server.update_check`, `accounts.list`,
/// `machine.status`, `notifications.status`, `guest.*`) with v0.9.5's `unknown variant`
/// error, and answers `ping`, `agent.list`, `pane.list`, `pane.read`, `pane.send_text`,
/// and `pane.send_keys`.
enum OrdinaryHerdrMock {
    static let host = "workstation.example"
}

struct OrdinaryHerdrMockTransport: HerdrTransport {
    private let server = OrdinaryHerdrMockServer()

    func roundTrip(_ requestLine: String) async throws -> String {
        let request = (try? JSONSerialization.jsonObject(with: Data(requestLine.utf8))) as? [String: Any] ?? [:]
        let id = request["id"] as? String ?? "mock"
        let method = request["method"] as? String ?? ""
        let params = request["params"] as? [String: Any] ?? [:]
        return server.answer(id: id, method: method, params: params)
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        let request = (try? JSONSerialization.jsonObject(with: Data(requestLine.utf8))) as? [String: Any] ?? [:]
        let id = request["id"] as? String ?? "mock"
        let method = request["method"] as? String ?? ""
        return AsyncThrowingStream { continuation in
            if method == "pane.stream" {
                continuation.yield(server.unknownVariant(id: id, method: method))
            }
            continuation.finish()
        }
    }
}

private final class OrdinaryHerdrMockServer: @unchecked Sendable {
    private let lock = NSLock()
    private var screens: [String: String] = [
        "w1:p1": """
        \u{001B}[1mnotes-helper\u{001B}[0m · claude · ~/projects/notes
        > Summarize the quarterly checklist
        Done — 3 items ready for review:
          1. Update release notes
          2. Verify backup schedule
          3. Archive draft outlines
        \u{001B}[32mReady for next task\u{001B}[0m
        $ 
        """,
        "w1:p2": """
        \u{001B}[1mtest-runner\u{001B}[0m · codex · ~/projects/web
        Running unit suite (42/48 passing)...
        """
    ]
    private var revisions: [String: UInt64] = ["w1:p1": 1, "w1:p2": 1]

    func answer(id: String, method: String, params: [String: Any]) -> String {
        lock.lock()
        defer { lock.unlock() }
        switch method {
        case "ping":
            return ok(id, #"{"type":"pong","version":"0.9.5","protocol":22,"capabilities":{"live_handoff":true,"detached_server_daemon":false,"endpoint_protocol_generation":1,"surface_interest":true,"health_check":true,"ssh_agent_registration":true}}"#)
        case "agent.list":
            return ok(id, #"{"type":"agent_list","agents":[{"terminal_id":"term_demo_0001","agent":"claude","name":"notes-helper","agent_status":"idle","workspace_id":"w1","tab_id":"w1:t1","pane_id":"w1:p1","focused":true,"state_change_seq":1,"cwd":"/Users/alex/projects/notes","foreground_cwd":"/Users/alex/projects/notes","revision":1},{"terminal_id":"term_demo_0002","agent":"codex","name":"test-runner","agent_status":"working","workspace_id":"w1","tab_id":"w1:t1","pane_id":"w1:p2","focused":false,"state_change_seq":2,"cwd":"/Users/alex/projects/web","foreground_cwd":"/Users/alex/projects/web","revision":1}]}"#)
        case "agent.get":
            let target = params["target"] as? String ?? "w1:p1"
            if target == "w1:p2" {
                return ok(id, #"{"type":"agent_info","agent":{"terminal_id":"term_demo_0002","agent":"codex","name":"test-runner","agent_status":"working","workspace_id":"w1","tab_id":"w1:t1","pane_id":"w1:p2","focused":false,"state_change_seq":2,"cwd":"/Users/alex/projects/web","foreground_cwd":"/Users/alex/projects/web","revision":1}}"#)
            }
            return ok(id, #"{"type":"agent_info","agent":{"terminal_id":"term_demo_0001","agent":"claude","name":"notes-helper","agent_status":"idle","workspace_id":"w1","tab_id":"w1:t1","pane_id":"w1:p1","focused":true,"state_change_seq":1,"cwd":"/Users/alex/projects/notes","foreground_cwd":"/Users/alex/projects/notes","revision":1}}"#)
        case "pane.list":
            return ok(id, #"{"type":"pane_list","panes":[{"pane_id":"w1:p1","terminal_id":"term_demo_0001","workspace_id":"w1","tab_id":"w1:t1","focused":true,"cwd":"/Users/alex/projects/notes","foreground_cwd":"/Users/alex/projects/notes","agent_status":"idle","scroll":{"offset_from_bottom":0,"max_offset_from_bottom":0,"viewport_rows":40},"revision":1},{"pane_id":"w1:p2","terminal_id":"term_demo_0002","workspace_id":"w1","tab_id":"w1:t1","focused":false,"cwd":"/Users/alex/projects/web","foreground_cwd":"/Users/alex/projects/web","agent_status":"working","scroll":{"offset_from_bottom":0,"max_offset_from_bottom":0,"viewport_rows":40},"revision":1}]}"#)
        case "pane.read", "agent.read":
            let paneID = (params["pane_id"] as? String) ?? (params["target"] as? String) ?? "w1:p1"
            let source = params["source"] as? String ?? "recent"
            let format = params["format"] as? String ?? "ansi"
            let text = screens[paneID] ?? ""
            let rev = revisions[paneID] ?? 1
            let payload: [String: Any] = [
                "type": "pane_read",
                "read": [
                    "pane_id": paneID,
                    "workspace_id": "w1",
                    "tab_id": "w1:t1",
                    "source": source,
                    "format": format,
                    "text": text,
                    "revision": rev,
                    "truncated": false
                ]
            ]
            return encodeResult(id: id, result: payload)
        case "pane.send_text":
            if let paneID = params["pane_id"] as? String, let text = params["text"] as? String {
                screens[paneID, default: ""] += text
                revisions[paneID, default: 1] &+= 1
            }
            return ok(id, #"{"type":"ok"}"#)
        case "pane.send_keys", "agent.send_keys", "agent.prompt", "agent.rename", "pane.close":
            return ok(id, #"{"type":"ok"}"#)
        default:
            return unknownVariant(id: id, method: method)
        }
    }

    func unknownVariant(id: String, method: String) -> String {
        let message = "invalid request: unknown variant `\(method)`, expected one of `ping`, `agent.list`, `pane.list`, `pane.read`, `pane.send_text`, `pane.send_keys`"
        return encodeError(id: id, code: "invalid_request", message: message)
    }

    private func ok(_ id: String, _ rawResult: String) -> String {
        #"{"id":"\#(id)","result":\#(rawResult)}"#
    }

    private func encodeResult(id: String, result: [String: Any]) -> String {
        let envelope: [String: Any] = ["id": id, "result": result]
        let data = (try? JSONSerialization.data(withJSONObject: envelope)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private func encodeError(id: String, code: String, message: String) -> String {
        let envelope: [String: Any] = ["id": id, "error": ["code": code, "message": message]]
        let data = (try? JSONSerialization.data(withJSONObject: envelope)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
#endif
