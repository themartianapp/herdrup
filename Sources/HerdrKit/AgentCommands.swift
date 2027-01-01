import Foundation

// MARK: - Wire (agent.commands.list / agent.commands.run)

/// One of omp's "/" commands (`jerryfane/herdr#1321`).
public struct AgentCommand: Decodable, Equatable, Sendable {
    public struct Option: Decodable, Equatable, Sendable {
        public let name: String
        public let description: String?
    }

    /// What choosing the command leads to. A kind this app does not know runs like `run`.
    public enum Kind: String, Sendable {
        case run, window, models, thinking
    }

    /// Without the slash.
    public let name: String
    public let description: String?
    /// The argument as omp writes it: `<title>` must be typed, `[focus]` may be.
    public let hint: String?
    public let options: [Option]
    public let kind: Kind
    /// Running it stops the answer omp is writing.
    public let interrupts: Bool

    enum CodingKeys: String, CodingKey {
        case name, description, hint, options, kind, interrupts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        hint = try c.decodeIfPresent(String.self, forKey: .hint)
        options = try c.decodeIfPresent([Option].self, forKey: .options) ?? []
        kind = Kind(rawValue: try c.decode(String.self, forKey: .kind)) ?? .run
        interrupts = try c.decodeIfPresent(Bool.self, forKey: .interrupts) ?? false
    }

    public var needsText: Bool { hint?.hasPrefix("<") == true }

    /// Our own words for the commands people use most; omp's for the rest.
    public var summary: String {
        Self.useful.first { $0.name == name }?.summary ?? description ?? ""
    }

    /// The useful commands, in the order they are listed in.
    fileprivate static let useful: [(name: String, summary: String)] = [
        ("model", "Change the model"),
        ("effort", "How long it thinks"),
        ("plan", "Plan first, then build"),
        ("compact", "Make room, keep a summary"),
        ("usage", "How much of your plan is used"),
        ("rename", "Rename this chat"),
        ("review", "Check the changes"),
    ]
}

/// A model omp can use, in the server's order.
public struct AgentCommandModel: Decodable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let provider: String
    public let providerName: String
    /// The thinking levels it has, least first.
    public let thinking: [String]

    enum CodingKeys: String, CodingKey {
        case id, name, provider, thinking
        case providerName = "provider_name"
    }

    /// How `/model` and `current.model` name it.
    public var reference: String { provider + "/" + id }
}

/// The model and thinking level omp uses now; either may be unknown.
public struct AgentCommandCurrent: Decodable, Equatable, Sendable {
    public let model: String?
    public let thinking: String?

    public init(model: String? = nil, thinking: String? = nil) {
        self.model = model
        self.thinking = thinking
    }
}

/// `agent.commands.list`.
public struct AgentCommandList: Decodable, Equatable, Sendable {
    /// The useful ones first, then A to Z.
    public let commands: [AgentCommand]
    public let models: [AgentCommandModel]
    public var current: AgentCommandCurrent
    public let signedIn: Bool

    enum CodingKeys: String, CodingKey {
        case commands, models, current
        case signedIn = "signed_in"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let useful = AgentCommand.useful.map(\.name)
        let rank = { (command: AgentCommand) in useful.firstIndex(of: command.name) ?? useful.count }
        commands = try c.decode([AgentCommand].self, forKey: .commands).sorted {
            (rank($0), $0.name) < (rank($1), $1.name)
        }
        models = try c.decodeIfPresent([AgentCommandModel].self, forKey: .models) ?? []
        current = try c.decodeIfPresent(AgentCommandCurrent.self, forKey: .current) ?? AgentCommandCurrent()
        signedIn = try c.decodeIfPresent(Bool.self, forKey: .signedIn) ?? true
    }

    public func command(named name: String) -> AgentCommand? {
        commands.first { $0.name == name }
    }

    public func model(_ reference: String?) -> AgentCommandModel? {
        models.first { $0.reference == reference }
    }

    /// The model's name, or its id when the list does not hold it.
    public func modelName(_ reference: String?) -> String? {
        model(reference)?.name ?? reference?.split(separator: "/").last.map(String.init)
    }

    public static func levelName(_ level: String) -> String {
        level == "xhigh" ? "Extra high" : level.prefix(1).uppercased() + level.dropFirst()
    }
}

/// `agent.commands.run`.
public struct AgentCommandRun: Decodable, Equatable, Sendable {
    public enum Status: String, Decodable, Sendable {
        case done
        /// It opened a window in the terminal.
        case window
        /// Accepted; no answer came in time.
        case sent
    }

    public let status: Status
    public let output: String?
    public let current: AgentCommandCurrent?
}

struct AgentCommandRunParams: Encodable, Sendable {
    let target: String
    let command: String
}

// MARK: - The list above the message box

/// What the message box's text offers: the commands, one command's models, levels or options,
/// or the reminder that it waits for text.
public struct AgentCommandMenu: Equatable, Sendable {
    public enum Style: Equatable, Sendable { case commands, models, levels, options }

    public enum Choice: Equatable, Sendable {
        /// Puts this in the message box, which then offers the next step.
        case insert(String)
        case run(String)
    }

    public struct Row: Identifiable, Equatable, Sendable {
        public let id: String
        public let title: String
        public let detail: String
        /// Shown on the right: what the model or the level is now.
        public var value: String?
        public var isCurrent = false
        /// What Tab makes of the text.
        public let completion: String
        public let choice: Choice
    }

    public let style: Style
    /// The command whose step this is; nil for the commands themselves.
    public var title: String?
    public var subtitle = ""
    public var rows: [Row] = []
    /// A line in place of the rows.
    public var notice: String?
    /// The row highlighted until the arrows move: the current model or level while nothing is
    /// typed; nil for the first.
    private var startID: String?

    /// Whether `text` is a command being typed: one line whose first word starts with "/" and
    /// holds no second one (`/src/app.ts` is a path).
    public static func opens(for text: String) -> Bool {
        guard text.hasPrefix("/"), !text.contains(where: \.isNewline) else { return false }
        return !text.dropFirst().prefix { $0 != " " }.contains("/")
    }

    /// The menu for `text`; nil when it offers nothing.
    public init?(text: String, list: AgentCommandList) {
        guard Self.opens(for: text) else { return nil }
        let (name, argument) = Self.split(text)
        guard let argument else {
            style = .commands
            rows = Self.commandRows(matching: name.lowercased(), in: list)
            if rows.isEmpty { return nil }
            return
        }
        guard let command = list.command(named: name) else { return nil }
        let query = argument.trimmingCharacters(in: .whitespaces).lowercased()
        title = "/" + command.name
        subtitle = command.summary
        switch command.kind {
        case .models:
            style = .models
            title = "Model"
            subtitle = "Type to search"
            rows = Self.modelRows(matching: query, command: command, in: list)
            if !list.signedIn {
                rows = []
                notice = "Sign in to an AI in the terminal"
            } else if rows.isEmpty {
                notice = "No model matches"
            }
        case .thinking:
            style = .levels
            rows = Self.levelRows(matching: query, command: command, in: list)
            if rows.isEmpty { notice = "No level to choose" }
        case .run, .window:
            style = .options
            rows = Self.optionRows(matching: query, command: command)
        }
        if query.isEmpty { startID = rows.first(where: \.isCurrent)?.id }
    }

    // MARK: Keyboard

    /// The highlighted row: the one the arrows reached (`id`) while it is listed, else the
    /// one the menu starts on.
    public func highlighted(_ id: String?) -> Row? {
        rows.first { $0.id == id } ?? rows.first { $0.id == startID } ?? rows.first
    }

    /// The row `step` away from the highlighted one, around the ends.
    public func moved(_ step: Int, from id: String?) -> String? {
        guard let row = highlighted(id), let index = rows.firstIndex(of: row) else { return nil }
        return rows[(index + step + rows.count) % rows.count].id
    }

    // MARK: Sending

    /// What sending `text` as it stands does; nil when it is an ordinary message.
    public static func submission(of text: String, list: AgentCommandList) -> Choice? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard opens(for: text) else { return nil }
        let (name, argument) = split(text)
        guard let command = list.command(named: name) else { return nil }
        if argument == nil, command.needsText || command.kind == .models || command.kind == .thinking {
            return .insert(text + " ")
        }
        return .run(text)
    }

    // MARK: Rows

    /// The command's name and, once a space follows it, its argument.
    private static func split(_ text: String) -> (name: String, argument: String?) {
        let body = text.dropFirst()
        guard let space = body.firstIndex(of: " ") else { return (String(body), nil) }
        return (String(body[..<space]), String(body[body.index(after: space)...]))
    }

    private static func commandRows(matching query: String, in list: AgentCommandList) -> [Row] {
        let named = list.commands.filter { $0.name.lowercased().hasPrefix(query) }
        // A name typed in full leads, whatever else starts with it.
        let exact = named.filter { $0.name.lowercased() == query }
        let longer = named.filter { $0.name.lowercased() != query }
        let holding = list.commands.filter {
            let name = $0.name.lowercased()
            return !name.hasPrefix(query) && (name.contains(query) || $0.summary.lowercased().contains(query))
        }
        return (exact + longer + holding).map { command in
            let typed = "/" + command.name
            let steps = command.kind == .models || command.kind == .thinking
                || !command.options.isEmpty || command.needsText
            var row = Row(id: command.name, title: typed, detail: command.summary,
                          completion: steps || command.hint != nil ? typed + " " : typed,
                          choice: steps ? .insert(typed + " ") : .run(typed))
            switch command.kind {
            case .models: row.value = list.modelName(list.current.model)
            case .thinking: row.value = list.current.thinking.map(AgentCommandList.levelName)
            case .run, .window: break
            }
            return row
        }
    }

    private static func modelRows(matching query: String, command: AgentCommand,
                                  in list: AgentCommandList) -> [Row] {
        let named = list.models.filter { $0.name.lowercased().hasPrefix(query) }
        let holding = list.models.filter { model in
            !model.name.lowercased().hasPrefix(query)
                && [model.name, model.reference, model.providerName].contains { $0.lowercased().contains(query) }
        }
        return (named + holding).map { model in
            let typed = "/" + command.name + " " + model.reference
            return Row(id: model.reference, title: model.name, detail: model.providerName,
                       isCurrent: model.reference == list.current.model,
                       completion: typed, choice: .run(typed))
        }
    }

    private static func levelRows(matching query: String, command: AgentCommand,
                                  in list: AgentCommandList) -> [Row] {
        let levels = list.model(list.current.model)?.thinking ?? []
        return levels.filter {
            $0.hasPrefix(query) || AgentCommandList.levelName($0).lowercased().hasPrefix(query)
        }.map { level in
            let typed = "/" + command.name + " " + level
            return Row(id: level, title: AgentCommandList.levelName(level), detail: "",
                       isCurrent: level == list.current.thinking, completion: typed, choice: .run(typed))
        }
    }

    private static func optionRows(matching query: String, command: AgentCommand) -> [Row] {
        guard !command.options.isEmpty else { return [] }
        let typed = "/" + command.name
        // The command alone stays within reach of a tap when its argument may be left out.
        let plain = query.isEmpty && !command.needsText
            ? [Row(id: "", title: typed, detail: command.summary, completion: typed + " ", choice: .run(typed))]
            : []
        return plain + command.options.filter { $0.name.lowercased().hasPrefix(query) }.map { option in
            Row(id: option.name, title: option.name, detail: option.description ?? "",
                completion: typed + " " + option.name, choice: .run(typed + " " + option.name))
        }
    }
}
