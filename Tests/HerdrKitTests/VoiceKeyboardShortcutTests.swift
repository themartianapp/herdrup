import Foundation
import XCTest
@testable import HerdrKit

final class VoiceKeyboardShortcutTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "VoiceKeyboardShortcutTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func shortcut(_ key: VoiceKeyboardShortcut.Key,
                          _ modifiers: VoiceKeyboardShortcut.Modifiers) -> VoiceKeyboardShortcut? {
        try? VoiceKeyboardShortcut.make(key: key, modifiers: modifiers).get()
    }

    func testTheDefaultIsCommandShiftSpace() {
        XCTAssertEqual(VoiceKeyboardShortcut.default.key, .space)
        XCTAssertEqual(VoiceKeyboardShortcut.default.modifiers, [.command, .shift])
        XCTAssertEqual(VoiceKeyboardShortcut.default.displayString, "⇧⌘Space")
    }

    /// Plain typing, Shift included, must never start a capture.
    func testACombinationWithoutCommandOptionOrControlIsRefused() {
        XCTAssertEqual(VoiceKeyboardShortcut.make(key: .space, modifiers: []), .failure(.needsModifier))
        XCTAssertEqual(VoiceKeyboardShortcut.make(key: .character("v"), modifiers: .shift), .failure(.needsModifier))
        for modifier in [VoiceKeyboardShortcut.Modifiers.command, .option, .control] {
            XCTAssertNotNil(shortcut(.character("v"), modifier.union(.shift)), "\(modifier)")
        }
    }

    func testCombinationsTheSystemOrTheAppAlreadyAnswerAreRefused() {
        XCTAssertEqual(VoiceKeyboardShortcut.make(key: .space, modifiers: .command), .failure(.reserved))
        XCTAssertEqual(VoiceKeyboardShortcut.make(key: .space, modifiers: .control), .failure(.reserved))
        XCTAssertEqual(VoiceKeyboardShortcut.make(key: .character("c"), modifiers: .command), .failure(.reserved))
        XCTAssertEqual(VoiceKeyboardShortcut.make(key: .character("k"), modifiers: .command), .failure(.reserved))
        XCTAssertEqual(VoiceKeyboardShortcut.make(key: .return, modifiers: .command), .failure(.reserved))
        XCTAssertNotNil(shortcut(.character("k"), [.command, .shift]), "Shift makes another combination")
        XCTAssertNotNil(shortcut(.space, .option))
    }

    /// A Ctrl chord the voice shortcut takes never reaches a pane, so the shell's own job-control
    /// chords stay out of reach; other Ctrl chords (⌃V) and ⌃ with a further modifier stay free.
    func testShellControlChordsAreRefused() {
        for character: Character in ["c", "d", "z", "\\"] {
            XCTAssertEqual(VoiceKeyboardShortcut.make(key: .character(character), modifiers: .control),
                           .failure(.reserved), "⌃\(character)")
        }
        XCTAssertNil(VoiceKeyboardShortcut.decode("ctrl+c"), "a saved ⌃C no longer loads")
        XCTAssertNotNil(shortcut(.character("v"), .control))
        XCTAssertNotNil(shortcut(.character("c"), [.control, .option]))
    }

    func testDisplayListsControlOptionShiftCommandThenTheKey() {
        XCTAssertEqual(shortcut(.character("v"), [.shift, .control, .option, .command])?.displayString, "⌃⌥⇧⌘V")
        XCTAssertEqual(shortcut(.space, .option)?.displayString, "⌥Space")
        XCTAssertEqual(shortcut(.upArrow, .control)?.displayString, "⌃↑")
        XCTAssertEqual(shortcut(.return, [.command, .shift])?.displayString, "⇧⌘Return")
    }

    func testATypedCharacterNamesOneLowercasedPrintableKey() {
        XCTAssertEqual(VoiceKeyboardShortcut.Key.character(from: "V"), .character("v"))
        XCTAssertEqual(VoiceKeyboardShortcut.Key.character(from: "+"), .character("+"))
        XCTAssertNil(VoiceKeyboardShortcut.Key.character(from: ""))
        XCTAssertNil(VoiceKeyboardShortcut.Key.character(from: "ab"))
        XCTAssertNil(VoiceKeyboardShortcut.Key.character(from: " "))
        XCTAssertNil(VoiceKeyboardShortcut.Key.character(from: "\u{1B}"))
    }

    func testEncodingRoundTrips() {
        let shortcuts = [
            VoiceKeyboardShortcut.default,
            shortcut(.character("+"), .command),
            shortcut(.character("v"), [.command, .option, .control, .shift]),
            shortcut(.leftArrow, .option),
            shortcut(.delete, .control),
        ].compactMap { $0 }
        XCTAssertEqual(shortcuts.count, 5)
        for shortcut in shortcuts {
            XCTAssertEqual(VoiceKeyboardShortcut.decode(shortcut.encoded), shortcut, shortcut.encoded)
        }
        XCTAssertEqual(VoiceKeyboardShortcut.default.encoded, "cmd+shift+space")
    }

    /// A stored value that is malformed, or a combination no longer allowed, decodes to nothing.
    func testDecodingRefusesMalformedAndDisallowedValues() {
        for raw in ["", "cmd+", "cmd+shift+", "space", "shift+v", "cmd+space", "cmd+ab", "hyper+v"] {
            XCTAssertNil(VoiceKeyboardShortcut.decode(raw), raw)
        }
    }

    func testNothingSavedLoadsTheDefaultAndOffLoadsNone() {
        XCTAssertEqual(VoiceKeyboardShortcut.load(from: defaults), .default)

        VoiceKeyboardShortcut.save(nil, to: defaults)
        XCTAssertNil(VoiceKeyboardShortcut.load(from: defaults))

        let chosen = shortcut(.character("v"), [.command, .option])
        VoiceKeyboardShortcut.save(chosen, to: defaults)
        XCTAssertEqual(VoiceKeyboardShortcut.load(from: defaults), chosen)

        defaults.set("cmd+c", forKey: VoiceKeyboardShortcutKeys.shortcut)
        XCTAssertEqual(VoiceKeyboardShortcut.load(from: defaults), .default, "an invalid value falls back")
    }
}
