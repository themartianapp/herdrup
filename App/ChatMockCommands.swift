#if DEBUG
import Foundation

/// `HERDR_MOCK_COMMANDS=1`: the `chatview` mock's herdr-app takes omp's "/" commands, as a herdr
/// with `agent_commands` does (jerryfane/herdr#1321). `working`: herdr-app also reads working, so
/// a command that stops the answer asks first. Unset, the pong does not advertise it and the chat
/// must show no "/" button.
final class ChatMockCommands: @unchecked Sendable {
    static let shared = ChatMockCommands()
    private static var mode: String? { UITestConfig.environment["HERDR_MOCK_COMMANDS"] }
    static var enabled: Bool { mode != nil }
    static var capability: String { enabled ? #","agent_commands":true"# : "" }
    static var agentStatus: String? { mode == "working" ? "working" : nil }

    private let lock = NSLock()
    private var model = "anthropic/claude-opus-5-6"
    private var thinking = "high"

    private static let commands: [[String: Any]] = [
        ["name": "compact", "description": "Compact the conversation", "hint": "[focus]",
         "options": [], "kind": "run", "interrupts": true],
        ["name": "effort", "description": "Set the thinking level", "options": [], "kind": "thinking"],
        ["name": "extensions", "description": "Open the extensions window", "options": [], "kind": "window"],
        ["name": "fast", "description": "Turn fast mode on or off", "kind": "run",
         "options": [["name": "on", "description": "Answer faster"], ["name": "off", "description": "Usual speed"]]],
        ["name": "model", "description": "Switch model", "options": [], "kind": "models"],
        ["name": "plan", "description": "Plan mode", "options": [], "kind": "run"],
        ["name": "rename", "description": "Rename the session", "hint": "<title>", "options": [], "kind": "run"],
        ["name": "review", "description": "Review the changes", "options": [], "kind": "run"],
        ["name": "usage", "description": "Show usage", "options": [], "kind": "run"],
    ]

    private static let models: [[String: Any]] = [
        ["id": "anthropic/claude-opus-5-6", "name": "Claude Opus 5.6", "provider": "anthropic",
         "provider_name": "Anthropic", "thinking": ["off", "low", "medium", "high", "xhigh"]],
        ["id": "anthropic/claude-sonnet-5-6", "name": "Claude Sonnet 5.6", "provider": "anthropic",
         "provider_name": "Anthropic", "thinking": ["off", "low", "medium", "high"]],
        ["id": "openai/gpt-6", "name": "GPT-6", "provider": "openai",
         "provider_name": "OpenAI", "thinking": ["low", "medium", "high"]],
    ]

    private var current: [String: Any] { ["model": model, "thinking": thinking] }

    func list(id: String) -> String {
        lock.withLock {
            ChatMockConversation.encode(id: id, result: [
                "type": "agent_commands", "commands": Self.commands, "models": Self.models,
                "current": current, "signed_in": true,
            ])
        }
    }

    func run(id: String, params: [String: Any]) -> String {
        let line = params["command"] as? String ?? ""
        let name = String(line.prefix { $0 != " " })
        let argument = String(line.dropFirst(name.count + 1))
        return lock.withLock {
            var status = "done"
            var output = ""
            switch name {
            case "/model": model = argument
            case "/effort": thinking = argument
            case "/extensions": status = "window"
            case "/rename": output = "Renamed to \(argument)"
            case "/compact": output = "Made room"
            default: break
            }
            return ChatMockConversation.encode(id: id, result: [
                "type": "agent_command_run", "status": status, "output": output, "current": current,
            ])
        }
    }
}
#endif
