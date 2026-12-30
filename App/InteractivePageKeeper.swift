import HerdrKit
import UIKit
import WebKit

/// Pages of the side panel that keep their state while nothing shows them: their chat was left, or
/// another tab is up. A page is kept only as long as a remembered panel has its tab
/// (`SidePanelMemory`), so closing the tab, or losing the agent, the share or the machine, ends it.
/// While kept it can read no files.
@MainActor final class InteractivePageKeeper {
    static let shared = InteractivePageKeeper()
    static let maxPages = 3

    private var pages: [(key: String, web: WKWebView, coordinator: InteractivePageWebView.Coordinator)] = []

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { InteractivePageKeeper.shared.end { _ in true } }
        }
    }

    static func key(for file: ChatFile) -> String {
        "\(file.hostId)\n\(file.paneId)\n\(file.path)"
    }

    /// False when the page is not worth keeping or nobody can come back to it; the caller ends it.
    func keep(_ web: WKWebView, _ coordinator: InteractivePageWebView.Coordinator) -> Bool {
        guard let key = coordinator.keepKey, coordinator.canBeKept, SidePanelMemory.hasPage(key) else { return false }
        end { $0 == key }
        coordinator.suspend()
        pages.append((key, web, coordinator))
        if pages.count > Self.maxPages {
            let oldest = pages.removeFirst()
            oldest.coordinator.teardown(webView: oldest.web)
        }
        return true
    }

    /// The page running under `key`, which is the caller's from here on.
    func take(_ key: String) -> InteractivePageWebView.Coordinator? {
        guard let index = pages.firstIndex(where: { $0.key == key }) else { return nil }
        let page = pages.remove(at: index)
        page.coordinator.keptWebView = page.web
        return page.coordinator
    }

    /// Ends the pages whose tab no remembered panel has any more.
    func prune() {
        end { !SidePanelMemory.hasPage($0) }
    }

    private func end(where shouldEnd: (String) -> Bool) {
        guard !pages.isEmpty else { return }
        let ended = pages.filter { shouldEnd($0.key) }
        pages.removeAll { shouldEnd($0.key) }
        for page in ended { page.coordinator.teardown(webView: page.web) }
    }
}
