import SwiftUI
import WidgetKit

/// The widget extension's entry point: the agent-session Live Activity (Dynamic Island +
/// lock-screen banner) and, on iOS 18, the "Dictate to herdrup" control. No home-screen
/// widgets yet.
@main
struct HerdrWidgetBundle: WidgetBundle {
    var body: some Widget {
        AgentLiveActivity()
        if #available(iOS 18.0, *) {
            DictateControl()
        }
    }
}
