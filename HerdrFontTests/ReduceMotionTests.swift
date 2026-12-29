import HerdrKit
import SwiftUI
import UIKit
import XCTest
@testable import Herdr

/// Under Reduce Motion a view changes place at once (#1017). Read from where the layers are
/// drawn: a layer drawn in more places than its old one and its new one slid between them.
@MainActor
extension ActivitySpinnerTests {
    private final class Page: ObservableObject {
        @Published var mode = ChatPreference.Mode.chat
    }

    private struct Switch: View {
        @ObservedObject var page: Page
        var body: some View { ChatTerminalSwitch(mode: $page.mode) }
    }

    private struct Offline: HerdrTransport {
        func roundTrip(_ requestLine: String) async throws -> String { throw URLError(.notConnectedToInternet) }
        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
    }

    func testReduceMotionFoldsTheTopicsColumnAtOnce() async throws {
        let model = TopicsModel(target: "reduce-motion-test")
        defer { model.columnHidden = false }
        for reduceMotion in [false, true] {
            model.columnHidden = false
            let pane = TopicsPane(client: HerdrClient(transport: Offline()), model: model, viewer: .owner,
                                  eventsPaneID: nil, isActive: false, live: false, inboxPreview: nil,
                                  onOpenInbox: {}, onOpenTerminal: {})
                .environment(\.horizontalSizeClass, .regular)
            // As the page's switch does (`selectMode`).
            let slid = try await slides(pane, reduceMotion: reduceMotion) {
                withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) { model.columnHidden = true }
            }
            XCTAssertEqual(slid, !reduceMotion, "the conversation beside the column, Reduce Motion \(reduceMotion)")
        }
    }

    func testReduceMotionMovesTheChatTerminalHighlightAtOnce() async throws {
        for reduceMotion in [false, true] {
            let page = Page()
            let slid = try await slides(Switch(page: page), reduceMotion: reduceMotion) {
                withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) { page.mode = .terminal }
            }
            XCTAssertEqual(slid, !reduceMotion, "the highlight, Reduce Motion \(reduceMotion)")
        }
    }

    /// Shows `view`, makes `change`, and says whether any layer was drawn on the way.
    private func slides(_ view: some View, reduceMotion: Bool, change: () -> Void) async throws -> Bool {
        let window = UIWindow(windowScene: try await HostApp.scene())
        let host = UIHostingController(rootView: view.environment(\._accessibilityReduceMotion, reduceMotion))
        let container = UIViewController()
        window.rootViewController = container
        window.isHidden = false
        container.addChild(host)
        container.view.addSubview(host.view)
        host.view.frame = CGRect(x: 0, y: 0, width: 700, height: 700)
        host.didMove(toParent: container)
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(500))

        var places: [CALayer: [CGRect]] = [:]
        func read(_ layer: CALayer, in drawnWindow: CALayer) {
            if let drawn = layer.presentation() {
                let place = drawn.convert(drawn.bounds, to: drawnWindow)
                let known = places[layer, default: []].contains {
                    abs($0.minX - place.minX) < 0.5 && abs($0.minY - place.minY) < 0.5
                }
                if !known { places[layer, default: []].append(place) }
            }
            for sublayer in layer.sublayers ?? [] { read(sublayer, in: drawnWindow) }
        }
        read(host.view.layer, in: try XCTUnwrap(window.layer.presentation(), "the window was never drawn"))
        change()
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(8))
            read(host.view.layer, in: try XCTUnwrap(window.layer.presentation(), "the window was never drawn"))
        }
        return places.values.contains { $0.count > 2 }
    }
}
