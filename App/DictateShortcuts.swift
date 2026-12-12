import AppIntents

/// Puts "Dictate to herdrup" in Shortcuts and Siri with no setup, so it can go straight on the
/// Action Button or Back Tap.
struct DictateShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: DictateToHerdrUpIntent(),
            phrases: ["Dictate to \(.applicationName)"],
            shortTitle: "Dictate",
            systemImageName: "mic.fill"
        )
    }
}
