#if DEBUG
import SwiftUI

struct ActionMeasurementView: View {
    @State private var step = 0

    var action: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { step += 1 }
            .accessibilityElement()
            .accessibilityLabel("Dismiss")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { step += 1 }
    }

    var body: some View {
        VStack {
            if step < 2 {
                action.accessibilityIdentifier("dismiss")
                    .accessibilityHidden(step == 1)
                    .padding(.leading, 20)
                    .allowsHitTesting(step == 0)
                    .frame(height: 60)
            }
            action.accessibilityIdentifier("faded").opacity(0).frame(height: 40)
            action.accessibilityLabel("No identifier").accessibilityHidden(true).frame(height: 40)
            Text("Ordinary leaf").accessibilityIdentifier("ordinary").accessibilityHidden(true)
            Color.clear.accessibilityElement()
                .accessibilityLabel("Display only")
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("display")
                .accessibilityHidden(true)
                .frame(height: 40)
            VStack {
                Text("Hidden parent")
                action.accessibilityIdentifier("nested").frame(height: 40)
            }.accessibilityHidden(true)
            Button("Remove") { step += 1 }.accessibilityIdentifier("remove")
            Text("Step \(step)").accessibilityIdentifier("phase")
        }
    }
}
#endif
