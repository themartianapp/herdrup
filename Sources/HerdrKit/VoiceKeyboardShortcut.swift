import Foundation

/// Local-only `UserDefaults` key for the voice keyboard shortcut (Settings › Voice). Kept out of
/// `SyncVoiceSettingKey`: whether a device has a hardware keyboard, and which combination its
/// owner reaches for there, is a per-device choice.
public enum VoiceKeyboardShortcutKeys {
    public static let shortcut = "voice.keyboardShortcut"
}

/// The hardware-keyboard combination that starts a voice capture and, pressed again, finishes it
/// like Done. At least one of ⌘, ⌥ or ⌃ is part of it, so plain typing never triggers it.
public struct VoiceKeyboardShortcut: Equatable, Hashable, Sendable {
    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let command = Modifiers(rawValue: 1 << 0)
        public static let option = Modifiers(rawValue: 1 << 1)
        public static let control = Modifiers(rawValue: 1 << 2)
        public static let shift = Modifiers(rawValue: 1 << 3)

        /// One of these makes a combination plain typing (Shift included) never produces.
        public static let typingSafe: Modifiers = [.command, .option, .control]
    }

    public enum Key: Hashable, Sendable {
        case space
        case `return`
        case tab
        case delete
        case upArrow
        case downArrow
        case leftArrow
        case rightArrow
        /// One printable character, lowercased (the key's unshifted face for letters).
        case character(Character)

        /// The key a single typed character names: lowercased, one printable non-space
        /// character, or nil.
        public static func character(from text: String) -> Key? {
            let lowered = text.lowercased()
            guard lowered.count == 1, let character = lowered.first,
                  !character.isWhitespace,
                  !character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { return nil }
            return .character(character)
        }
    }

    /// Why a combination cannot be the shortcut.
    public enum Problem: Error, Equatable, Sendable {
        /// Neither ⌘, ⌥ nor ⌃: typing (Shift included) would trigger it.
        case needsModifier
        /// iPadOS, text editing, the terminal or another herdrup shortcut already answers it.
        case reserved

        public var message: String {
            switch self {
            case .needsModifier: return "Include \u{2318}, \u{2325} or \u{2303}, so typing never starts it."
            case .reserved: return "That combination is taken by iPadOS, the terminal or another shortcut."
            }
        }
    }

    public let key: Key
    public let modifiers: Modifiers

    private init(unchecked key: Key, modifiers: Modifiers) {
        self.key = key
        self.modifiers = modifiers
    }

    /// ⇧⌘Space.
    public static let `default` = VoiceKeyboardShortcut(unchecked: .space, modifiers: [.command, .shift])

    /// The shortcut for `key` with `modifiers`, or why it cannot be one.
    public static func make(key: Key, modifiers: Modifiers) -> Result<VoiceKeyboardShortcut, Problem> {
        guard !modifiers.isDisjoint(with: .typingSafe) else { return .failure(.needsModifier) }
        let shortcut = VoiceKeyboardShortcut(unchecked: key, modifiers: modifiers)
        guard !reserved.contains(shortcut) else { return .failure(.reserved) }
        return .success(shortcut)
    }

    /// Combinations iPadOS keeps for itself, text editing relies on, a terminal pane needs, or
    /// herdrup already binds (`keyboardShortcuts` in HerdrApp, the composer's ⌘↩, the pane's
    /// ⌘F/⌘R, Topics' ⌥⌘T).
    private static let reserved: Set<VoiceKeyboardShortcut> = {
        func chord(_ key: Key, _ modifiers: Modifiers) -> VoiceKeyboardShortcut {
            VoiceKeyboardShortcut(unchecked: key, modifiers: modifiers)
        }
        func cmd(_ character: Character, _ extra: Modifiers = []) -> VoiceKeyboardShortcut {
            chord(.character(character), extra.union(.command))
        }
        func ctrl(_ character: Character) -> VoiceKeyboardShortcut {
            chord(.character(character), .control)
        }
        return [
            // iPadOS: Spotlight, input source, app switcher, Home, quit/close, screenshots.
            chord(.space, .command), chord(.space, .control),
            chord(.tab, .command), chord(.tab, [.command, .shift]),
            cmd("h"), cmd("q"), cmd("w"), cmd("3", .shift), cmd("4", .shift), cmd("5", .shift),
            // Text editing.
            cmd("a"), cmd("c"), cmd("v"), cmd("x"), cmd("z"), cmd("z", .shift),
            // Terminal: a voice shortcut on these would take interrupt, EOF, suspend and quit
            // away from every pane (LiveTerminalView drops the pane's own chord for it).
            ctrl("c"), ctrl("d"), ctrl("z"), ctrl("\\"),
            // herdrup.
            cmd("k"), cmd("/"), cmd("f"), cmd("r"), cmd("="), cmd("-"), cmd("0"), cmd("t", .option),
            chord(.return, .command),
        ]
    }()

    // MARK: - Display

    /// "⇧⌘Space": modifiers in the order iPadOS menus list them (⌃ ⌥ ⇧ ⌘), then the key.
    public var displayString: String {
        var text = ""
        if modifiers.contains(.control) { text += "\u{2303}" }
        if modifiers.contains(.option) { text += "\u{2325}" }
        if modifiers.contains(.shift) { text += "\u{21E7}" }
        if modifiers.contains(.command) { text += "\u{2318}" }
        return text + Self.displayName(of: key)
    }

    private static func displayName(of key: Key) -> String {
        switch key {
        case .space: return "Space"
        case .return: return "Return"
        case .tab: return "Tab"
        case .delete: return "Delete"
        case .upArrow: return "\u{2191}"
        case .downArrow: return "\u{2193}"
        case .leftArrow: return "\u{2190}"
        case .rightArrow: return "\u{2192}"
        case .character(let character): return String(character).uppercased()
        }
    }

    // MARK: - Storage

    /// The stored value for "no shortcut".
    static let offValue = "off"

    private static let modifierTokens: [(token: String, modifier: Modifiers)] = [
        ("cmd", .command), ("opt", .option), ("ctrl", .control), ("shift", .shift),
    ]

    private static let keyTokens: [(token: String, key: Key)] = [
        ("space", .space), ("return", .return), ("tab", .tab), ("delete", .delete),
        ("up", .upArrow), ("down", .downArrow), ("left", .leftArrow), ("right", .rightArrow),
    ]

    /// "cmd+shift+space": modifier tokens, then the key's token or its character.
    public var encoded: String {
        let modifierPart = Self.modifierTokens
            .filter { modifiers.contains($0.modifier) }
            .map { $0.token + "+" }
            .joined()
        let keyPart: String
        if case .character(let character) = key {
            keyPart = String(character)
        } else {
            keyPart = Self.keyTokens.first { $0.key == key }?.token ?? ""
        }
        return modifierPart + keyPart
    }

    /// The shortcut `encoded` names, or nil when it is malformed or no longer allowed.
    public static func decode(_ encoded: String) -> VoiceKeyboardShortcut? {
        var rest = Substring(encoded)
        var modifiers: Modifiers = []
        while let match = modifierTokens.first(where: { rest.hasPrefix($0.token + "+") }) {
            modifiers.insert(match.modifier)
            rest = rest.dropFirst(match.token.count + 1)
        }
        let key = keyTokens.first { $0.token == rest }?.key ?? Key.character(from: String(rest))
        guard let key, case .success(let shortcut) = make(key: key, modifiers: modifiers) else { return nil }
        return shortcut
    }

    /// The saved choice: nil when turned off; the default when nothing (or nothing valid) is saved.
    public static func load(from defaults: UserDefaults) -> VoiceKeyboardShortcut? {
        guard let raw = defaults.string(forKey: VoiceKeyboardShortcutKeys.shortcut) else { return .default }
        if raw == offValue { return nil }
        return decode(raw) ?? .default
    }

    /// Saves `shortcut`, or Off for nil.
    public static func save(_ shortcut: VoiceKeyboardShortcut?, to defaults: UserDefaults) {
        defaults.set(shortcut?.encoded ?? offValue, forKey: VoiceKeyboardShortcutKeys.shortcut)
    }
}
