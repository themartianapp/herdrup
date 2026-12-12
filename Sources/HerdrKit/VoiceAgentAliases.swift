import Foundation

/// User-added spoken aliases for agents, stored locally per connected host in `UserDefaults`.
///
/// Keyed by the agent's name (case-insensitive), not its pane id: a pane id changes when an agent
/// restarts, its name does not. Never synced: aliases describe how one person pronounces names.
public struct VoiceAgentAliases: Equatable, Sendable {
    public static let keyPrefix = "voice.agentAliases.v1."
    public static let maxAliasLength = 60
    public static let maxAliasesPerAgent = 12

    /// Lowercased agent name -> aliases in the order they were added.
    public private(set) var byAgent: [String: [String]]

    public init(byAgent: [String: [String]] = [:]) {
        self.byAgent = byAgent
    }

    /// The `UserDefaults` key for `host` (the canonical `host:port` key; empty for the mock).
    public static func defaultsKey(host: String) -> String {
        keyPrefix + (host.isEmpty ? "local" : host)
    }

    public static func load(from defaults: UserDefaults, host: String) -> VoiceAgentAliases {
        guard let data = defaults.data(forKey: defaultsKey(host: host)),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data)
        else { return VoiceAgentAliases() }
        var aliases = VoiceAgentAliases()
        for (agent, list) in decoded {
            for alias in list { aliases.add(alias, for: agent) }
        }
        return aliases
    }

    public func save(to defaults: UserDefaults, host: String) {
        let key = Self.defaultsKey(host: host)
        let kept = byAgent.filter { !$0.value.isEmpty }
        guard !kept.isEmpty, let data = try? JSONEncoder().encode(kept) else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(data, forKey: key)
    }

    public func aliases(for agentName: String) -> [String] {
        byAgent[Self.agentKey(agentName)] ?? []
    }

    /// Adds `alias` for `agentName`. Returns false for a blank, over-long, duplicate (case
    /// insensitive) alias, or once the agent has ``maxAliasesPerAgent`` aliases.
    @discardableResult
    public mutating func add(_ alias: String, for agentName: String) -> Bool {
        let cleaned = alias
            .components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.agentKey(agentName)
        guard !cleaned.isEmpty, cleaned.count <= Self.maxAliasLength, !key.isEmpty else { return false }
        var list = byAgent[key] ?? []
        guard list.count < Self.maxAliasesPerAgent,
              !list.contains(where: { $0.caseInsensitiveCompare(cleaned) == .orderedSame })
        else { return false }
        list.append(cleaned)
        byAgent[key] = list
        return true
    }

    public mutating func remove(_ alias: String, for agentName: String) {
        let key = Self.agentKey(agentName)
        guard var list = byAgent[key] else { return }
        list.removeAll { $0.caseInsensitiveCompare(alias) == .orderedSame }
        byAgent[key] = list.isEmpty ? nil : list
    }

    static func agentKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The spoken-name name of a roster agent: its assigned name, else its display label.
    public static func spokenName(of info: AgentInfo) -> String {
        let name = info.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? info.displayName : name
    }

    /// The agents a voice command may name: every live (non-archived) roster agent with its aliases.
    public func voiceAgents(from roster: [AgentInfo]) -> [VoiceAgent] {
        roster.filter { !$0.isArchived }.map { info in
            let name = Self.spokenName(of: info)
            return VoiceAgent(id: info.paneID, name: name, aliases: aliases(for: name))
        }
    }

    /// Agent names and aliases for the recogniser's vocabulary (`contextualStrings`, cloud prompt),
    /// so speech recognition spells them right in the first place. Deduplicated, order kept.
    public static func vocabulary(for agents: [VoiceAgent]) -> [String] {
        var seen: Set<String> = []
        var terms: [String] = []
        for agent in agents {
            for form in agent.spokenForms {
                let term = form.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { continue }
                terms.append(term)
            }
        }
        return terms
    }
}
