#if DEBUG
import Foundation

/// `HERDR_MOCK_SIGNIN=1`: the `chatview` mock's herdr-app is an omp that was never signed in,
/// in a chat without messages yet, on a herdr with `agent_signin` (jerryfane/herdr#1320). It
/// refuses messages until a sign-in is done. `setup`: omp waits for something else. `old`: the
/// machine cannot sign in from here. `no-codes`: ChatGPT refuses the sign-in with a code.
/// An answer with "wrong" in it is refused. `HERDR_MOCK_SIGNIN_PORT`: where Claude's page comes
/// back to, so that simulators on one Mac do not share it.
final class ChatMockSignIn: @unchecked Sendable {
    static let shared = ChatMockSignIn()
    private static var mode: String? { UITestConfig.environment["HERDR_MOCK_SIGNIN"] }
    private static var port: Int { UITestConfig.environment["HERDR_MOCK_SIGNIN_PORT"].flatMap(Int.init) ?? 54545 }
    static var enabled: Bool { mode != nil }
    static var capability: String { enabled && mode != "old" ? #","agent_signin":true"# : "" }

    private let lock = NSLock()

    /// The messages that wait stay on the device: those of an earlier run must not count in this one.
    private init() {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("waiting-messages.") {
            defaults.removeObject(forKey: key)
        }
    }

    private var signin: [String: Any]?
    private var started = 0
    /// Polls a code still waits for its page.
    private var pollsLeft = 0
    private var doneAt: Date?

    private static let providers: [[String: Any]] = [
        ["id": "openai-codex-device", "name": "ChatGPT Plus/Pro (device code)", "kind": "code", "suggested": true],
        ["id": "anthropic", "name": "Anthropic (Claude Pro/Max)", "kind": "browser", "suggested": true],
        ["id": "google", "name": "Google Gemini", "kind": "key", "suggested": true],
        ["id": "openrouter", "name": "OpenRouter", "kind": "browser", "suggested": true],
        ["id": "cerebras", "name": "Cerebras", "kind": "key"],
        ["id": "deepseek", "name": "DeepSeek", "kind": "key"],
        ["id": "github-copilot", "name": "GitHub Copilot", "kind": "code"],
        ["id": "groq", "name": "Groq", "kind": "key"],
        ["id": "mistral", "name": "Mistral", "kind": "key"],
        ["id": "openai-codex", "name": "ChatGPT Plus/Pro", "kind": "browser"],
        ["id": "xai", "name": "xAI", "kind": "key"],
    ]

    /// herdr notices a sign-in a little after it is done.
    private var needsSetup: Bool { doneAt.map { Date().timeIntervalSince($0) < 2.5 } ?? true }

    /// For herdr-app's row; empty when it can answer.
    var setupJSON: String {
        guard Self.enabled, lock.withLock({ needsSetup }) else { return "" }
        return #","setup_required":{"reason":"\#(Self.mode == "setup" ? "setup" : "sign_in")"}"#
    }

    /// omp takes no message yet.
    var refusesPrompts: Bool { Self.enabled && lock.withLock { needsSetup } }

    func handle(_ method: String, id: String, params: [String: Any]) -> String {
        lock.withLock {
            switch method {
            case "agent.signin.options":
                return ChatMockConversation.encode(id: id, result: [
                    "type": "agent_signin_options", "providers": Self.providers,
                ])
            case "agent.signin.start":
                start(params["provider"] as? String ?? "")
            case "agent.signin.status":
                poll()
            default:
                guard let current = signin?["id"] as? String, current == params["signin_id"] as? String else {
                    return ChatMockConversation.error(id: id, code: "signin_not_found", message: "no such sign-in")
                }
                if method == "agent.signin.cancel" {
                    signin = nil
                } else {
                    submit(params["value"] as? String ?? "")
                }
            }
            var result: [String: Any] = ["type": "agent_signin"]
            result["signin"] = signin
            return ChatMockConversation.encode(id: id, result: result)
        }
    }

    private func start(_ provider: String) {
        started += 1
        var next: [String: Any] = ["id": "mock-\(started)", "provider": provider, "state": "waiting"]
        switch provider {
        case "openai-codex-device":
            next["url"] = "https://sign-in.invalid/device"
            next["user_code"] = "MOCK-12345"
            pollsLeft = 3
        case "github-copilot":
            next["input"] = ["kind": "text", "prompt": "GitHub Enterprise URL/domain (blank for github.com)"]
        case "anthropic", "openai-codex", "openrouter":
            next["url"] = "https://sign-in.invalid/\(provider)"
            next["input"] = ["kind": "code"]
            let callback: [String: Any] = provider == "openai-codex" ? ["port": 1455, "path": "/auth/callback"]
                : ["port": provider == "anthropic" ? Self.port : 54549, "path": "/callback"]
            next["callback"] = callback
        default:
            next["url"] = "https://sign-in.invalid/keys"
            next["input"] = ["kind": "key"]
        }
        signin = next
    }

    private func poll() {
        guard signin?["user_code"] != nil, signin?["state"] as? String == "waiting" else { return }
        pollsLeft -= 1
        if pollsLeft <= 0 { end(refusedWith: Self.mode == "no-codes" ? "failed" : nil) }
    }

    private func submit(_ value: String) {
        let isWrong = value.contains("wrong")
        switch (signin?["input"] as? [String: Any])?["kind"] as? String {
        case "text":
            guard value.isEmpty else { return end(refusedWith: "failed") }
            signin?["input"] = nil
            signin?["url"] = "https://sign-in.invalid/github"
            signin?["user_code"] = "MOCK-GITH"
            pollsLeft = 1_000
        case "code" where isWrong:
            signin?["input"] = ["kind": "code", "retry": true] as [String: Any]
        default:
            end(refusedWith: isWrong ? "rejected" : nil)
        }
    }

    private func end(refusedWith code: String?) {
        signin = signin?.filter { ["id", "provider"].contains($0.key) }
        signin?["state"] = code == nil ? "done" : "failed"
        if let code {
            signin?["error"] = ["code": code]
        } else {
            doneAt = Date()
        }
    }
}
#endif
