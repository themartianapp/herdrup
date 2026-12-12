import AppIntents
import SwiftUI
import WidgetKit

/// Control Center / Lock Screen / Action Button control (iOS 18) that opens herdrup dictating.
@available(iOS 18.0, *)
struct DictateControl: ControlWidget {
    static let kind = "com.jerryfane.herdr.widgets.dictate"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: DictateToHerdrUpIntent()) {
                Label("Dictate", systemImage: "mic.fill")
            }
        }
        .displayName("Dictate to herdrup")
        .description("Opens herdrup and starts dictating.")
    }
}
