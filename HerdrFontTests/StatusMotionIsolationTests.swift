import SwiftUI
import UIKit
import XCTest
@testable import Herdr

/// A status shape's endless animation belongs to the shape alone. Started with `withAnimation`,
/// it also took the layout moves of the same update: on an unfolded iPhone the composer and the
/// sidebar's section bar slid in from below every 0.8 s, the ring's own turn (23 Dec).
@MainActor
extension ActivitySpinnerTests {
    private final class Model: ObservableObject {
        @Published var working = false
        /// Runs in the update that shows the ring, ahead of the ring's own start.
        var onShown: () -> Void = {}
    }

    private final class Bar: UIView {}

    private struct BarView: UIViewRepresentable {
        let bar: Bar
        func makeUIView(context: Context) -> Bar { bar }
        func updateUIView(_ uiView: Bar, context: Context) {}
    }

    private struct Screen: View {
        @ObservedObject var model: Model
        let bar: Bar
        var body: some View {
            VStack(spacing: 0) {
                if model.working {
                    Color.clear.frame(height: 1).onAppear { model.onShown() }
                    Spinner()
                }
                Spacer(minLength: 0)
                BarView(bar: bar).frame(height: 50)
            }
            .environment(\.statusMotion, true)
        }
    }

    func testARingStartingDuringAResizeMovesNothingElse() async throws {
        // As the first test of a fresh app launch this can run before the app has its scene.
        var scene: UIWindowScene?
        for _ in 0..<200 {
            scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            if scene != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let window = UIWindow(windowScene: try XCTUnwrap(scene, "no window scene after 10 s"))
        let model = Model()
        let bar = Bar()
        let host = UIHostingController(rootView: Screen(model: model, bar: bar))
        host.safeAreaRegions = []
        let container = UIViewController()
        window.rootViewController = container
        window.isHidden = false
        container.addChild(host)
        container.view.addSubview(host.view)
        host.view.frame = CGRect(x: 0, y: 0, width: 300, height: 700)
        host.didMove(toParent: container)
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(300))

        model.onShown = {
            DispatchQueue.main.async { host.view.frame.size.height = 400 }
        }
        model.working = true
        try await Task.sleep(for: .milliseconds(1200))

        // Longer than one turn (0.8 s), read where the bar is drawn, not where it will end up.
        var drawn: [CGFloat] = []
        for _ in 0..<30 {
            // Never the model layer: it holds the bar's final place, so a run that drew nothing
            // would pass.
            let layer = try XCTUnwrap(bar.layer.presentation(), "the bar was never drawn")
            let drawnWindow = try XCTUnwrap(window.layer.presentation(), "the window was never drawn")
            drawn.append(layer.convert(CGPoint.zero, to: drawnWindow).y)
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(try XCTUnwrap(drawn.max()), 350, accuracy: 0.5, "\(drawn)")
        XCTAssertEqual(try XCTUnwrap(drawn.min()), 350, accuracy: 0.5, "\(drawn)")
    }
}
