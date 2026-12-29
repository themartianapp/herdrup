import HerdrKit
import SwiftUI

/// How an omp agent's page opens: its Topics, the Chat view (the default) or the terminal.
/// Settings holds the default, for the owner's pages and a guest's shared panes alike; the
/// page's switch overrides it per agent for the rest of the session. Topics exists only where
/// the server serves the agent's topics (`agent_topics`); elsewhere a Topics default opens the
/// Chat view, so agents without topics look as before.
enum ChatPreference {
    static let key = "chat.ompOpensIn"
    static let topics = "topics"
    static let chat = "chat"
    static let terminal = "terminal"
    static let defaultValue = chat

    /// Whether chat shows every step with raw tool names, commands and paths.
    /// Default is false (simple view: one quiet plain-word summary line per work group).
    static let showDetailsKey = "chat.showDetails"
    static let defaultShowDetails = false

    static var showDetails: Bool {
        UserDefaults.standard.bool(forKey: showDetailsKey)
    }

    /// Whether neighbouring agent messages fold into one line until opened (owner 2026-12-29).
    /// Default is true, stored per device.
    static let foldAgentMessagesKey = "chat.foldAgentMessages"
    static let defaultFoldAgentMessages = true

    static var foldAgentMessages: Bool {
        UserDefaults.standard.object(forKey: foldAgentMessagesKey) as? Bool ?? defaultFoldAgentMessages
    }

    /// The page's switch position.
    enum Mode: Equatable {
        case topics, chat, terminal
    }

    /// The last switch position per pane, in memory only: a relaunch goes back to the
    /// Settings default, as the owner asked ("remembers the last choice for the session").
    @MainActor private static var sessionChoice: [String: Mode] = [:]

    /// Settings' "Agents open in": Chat when unset or unknown.
    static var settingMode: Mode {
        switch UserDefaults.standard.string(forKey: key) ?? defaultValue {
        case terminal: return .terminal
        case topics: return .topics
        default: return .chat
        }
    }

    /// Whether Settings' "Agents open in" says Chat (or Topics, which opens Chat where the
    /// agent has no topics): anything but Terminal, unset included.
    static var opensInChat: Bool { settingMode != .terminal }

    @MainActor static func mode(paneID: String) -> Mode {
        sessionChoice[paneID] ?? settingMode
    }

    @MainActor static func remember(paneID: String, mode: Mode) {
        sessionChoice[paneID] = mode
    }

    /// The mode a page shows for the one asked for: Topics only where the agent has them,
    /// Chat only where it has a transcript, and the terminal otherwise.
    static func resolved(_ mode: Mode, chatAvailable: Bool, topicsAvailable: Bool) -> Mode {
        switch mode {
        case .topics where topicsAvailable: return .topics
        case .topics, .chat: return chatAvailable ? .chat : .terminal
        case .terminal: return .terminal
        }
    }

    /// omp agents support Chat (and optionally Topics).
    static func isOmp(_ agentKind: String?) -> Bool {
        AgentChatSupport.isOmp(agentKind)
    }

    /// Antigravity CLI (`agy`) agents support Chat when the server advertises `transcript_agy`.
    static func isAgy(_ agentKind: String?) -> Bool {
        AgentChatSupport.isAgy(agentKind)
    }

    /// Claude Code (`claude`) agents support Chat when the server advertises `transcript_claude`.
    static func isClaude(_ agentKind: String?) -> Bool {
        AgentChatSupport.isClaude(agentKind)
    }

    /// Codex (`codex`) agents support Chat when the server advertises `transcript_codex`.
    static func isCodex(_ agentKind: String?) -> Bool {
        AgentChatSupport.isCodex(agentKind)
    }

    /// Whether an agent kind may open in Chat once server capabilities resolve.
    static func maySupportChat(_ agentKind: String?) -> Bool {
        AgentChatSupport.maySupportChat(agentKind)
    }

    /// Whether Chat is available for `agentKind` given the server's capabilities.
    static func supportsChat(
        _ agentKind: String?,
        transcriptCapable: Bool,
        agyCapable: Bool,
        claudeCapable: Bool = false,
        codexCapable: Bool = false
    ) -> Bool {
        AgentChatSupport.supportsChat(
            agentKind,
            transcriptCapable: transcriptCapable,
            agyCapable: agyCapable,
            claudeCapable: claudeCapable,
            codexCapable: codexCapable
        )
    }

    /// Gaps between transcript retries while Chat is refused, in seconds.
    static var recoveryDelays: [UInt64] { AgentChatSupport.recoveryDelays }

    /// Whether a pane should poll at pane scope to recover from a temporary `transcript_unsupported`.
    static func needsRecovery(
        _ agentKind: String?,
        transcriptCapable: Bool,
        agyCapable: Bool,
        claudeCapable: Bool = false,
        codexCapable: Bool = false,
        unsupported: Bool
    ) -> Bool {
        AgentChatSupport.needsRecovery(
            agentKind,
            transcriptCapable: transcriptCapable,
            agyCapable: agyCapable,
            claudeCapable: claudeCapable,
            codexCapable: codexCapable,
            unsupported: unsupported
        )
    }
}

#if DEBUG
extension ChatPreference {
    /// UITestReset: the session's switch positions go, as a relaunch forgets them.
    @MainActor static func resetForUITest() {
        sessionChoice = [:]
    }
}
#endif

/// The owner page's `Chat | Terminal` switch, `Topics | Chat | Terminal` for an omp agent with
/// topics, `Topics | Terminal` for one whose own transcript is refused: a small centred control
/// under the header, the outlined pill (owner picks 2026-11-24, item 7, Before; herdrup-desktop
/// `.chat-terminal-switch`): a `surface` capsule with a hairline, 26 pt capsule segments in 13 pt
/// semibold, the chosen one filled `surfaceRaised` in ink, no shadow and no rule under it.
struct ChatTerminalSwitch: View {
    /// The mode the page shows (already resolved: never a mode the switch does not offer).
    @Binding var mode: ChatPreference.Mode
    /// The agent has topics: the switch offers Topics first.
    var showsTopics = false
    /// The agent's own conversation (the Inbox) can be shown: the switch offers Chat.
    var showsChat = true

    @Namespace private var modePill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            if showsTopics {
                segment("Topics", selected: mode == .topics, id: "chat-switch-topics") { mode = .topics }
            }
            if showsChat {
                segment("Chat", selected: mode == .chat, id: "chat-switch-chat") { mode = .chat }
            }
            segment("Terminal", selected: mode == .terminal, id: "chat-switch-terminal") { mode = .terminal }
        }
        .padding(3)
        // Glass like the header's back button and capsule: it floats over the content with them.
        .gramGlass(Capsule(), interactive: false)
        .animation(AppMotion.snappyMove(reduceMotion: reduceMotion), value: mode)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-switch")
    }

    private func segment(_ title: String, selected: Bool, id: String, action: @escaping () -> Void) -> some View {
        let height = (26 * Typography.scale).rounded()
        return Button {
            if !selected { AppHaptics.selection() }
            action()
        } label: {
            Text(title)
                .font(Typography.app(13, .semibold))
                .foregroundStyle(selected ? Palette.text : Palette.textDim)
                .padding(.horizontal, 16)
                .frame(height: height)
                .background {
                    if selected {
                        Capsule()
                            .fill(Palette.surfaceRaised)
                            .matchedGeometryEffect(id: "mode-pill", in: modePill)
                    }
                }
                // Drawn 26 pt, touched over 44: the segment reaches up and down past the track.
                .contentShape(.interaction, TouchTarget(dy: max(0, (44 - height) / 2)))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}
