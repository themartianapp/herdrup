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
        if ProcessInfo.processInfo.environment["HERDR_AX_PAIR_MEASURE"] == "1" {
            PairedActionMeasurementView()
        } else {
            singleActions
        }
    }

    private var singleActions: some View {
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

private struct PairedActionMeasurementView: View {
    @State private var front = 1

    var body: some View {
        VStack {
            ZStack {
                ForEach(0..<2, id: \.self) { slot in
                    let active = front == slot
                    ScrollView(.horizontal) {
                        Button("esc") { front = 1 - front }
                            .frame(width: 80, height: 44)
                            .accessibilityLabel("Escape")
                            .padding(.leading, 24)
                    }
                    .frame(width: 280, height: 50)
                    .offset(y: slot == 0 ? -60 : 60)
                    .id(slot)
                    .opacity(active ? 1 : 0)
                    .allowsHitTesting(active)
                    .ignoresSafeArea(.keyboard, edges: active ? [] : .all)
                    .zIndex(active ? 1 : 0)
                    .accessibilityHidden(!active)
                }
            }
            .frame(width: 280, height: 200)
            Text("Front \(front)").accessibilityIdentifier("pair-phase")
            Button("Swap") { front = 1 - front }.accessibilityIdentifier("pair-swap")
        }
    }
}
#endif
