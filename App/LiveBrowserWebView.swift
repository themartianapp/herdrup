import HerdrKit
import os
import SwiftUI
import UIKit
import WebKit

private let liveBrowserWebLog = Logger(subsystem: "herdrup", category: "live-browser-web")

/// Controls a clean `.nonPersistent()` `WKWebView` for the Step 4 Live Browser (`herdrup#1554`, `herdrup#1555`).
///
/// Security invariants:
/// - Always uses `WKWebsiteDataStore.nonPersistent()` (isolated from Safari, app cookies, and other tabs).
/// - Registers ZERO `WKScriptMessageHandler`s, so `window.webkit.messageHandlers` is empty and
///   unsolicited page-to-app messages are structurally impossible (`SPEC-step3-4` §5 #1, §8.10).
/// - Blocks non-`http`/`https` navigation (`file:`, `javascript:`, `data:`, etc.) and popup storms (`window.open`).
/// - Denies camera, microphone, and motion/orientation permission prompts.
/// - Comment mode picks use a one-time `CommentPickNonce` and crop a native `WKWebView.takeSnapshot`
///   at OUR overlay coordinates (`SPEC-step3-4` §9.8).
@MainActor @Observable
final class LiveBrowserWebViewController {
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isLoading = false
    private(set) var currentURL: URL?
    private(set) var pageTitle: String = ""
    private(set) var loadError: String?
    private(set) var crashed = false

    @ObservationIgnored weak var webView: WKWebView?
    @ObservationIgnored private var pendingURL: URL?
    @ObservationIgnored private var pendingHTML: (html: String, baseURL: URL?)?
    @ObservationIgnored private var approvedFormResubmission = false
    @ObservationIgnored var onNavigationStateChanged: (() -> Void)?
    @ObservationIgnored var onViewportChanged: (() -> Void)?

    func notifyViewportChanged() {
        onViewportChanged?()
    }

    func attach(_ webView: WKWebView) {
        self.webView = webView
        if let pendingHTML {
            self.pendingHTML = nil
            webView.loadHTMLString(pendingHTML.html, baseURL: pendingHTML.baseURL)
        } else if let pendingURL {
            self.pendingURL = nil
            webView.load(URLRequest(url: pendingURL))
        }
    }

    func resetForNewSession() {
        webView?.stopLoading()
        webView = nil
        pendingURL = nil
        pendingHTML = nil
        approvedFormResubmission = false
        canGoBack = false
        canGoForward = false
        isLoading = false
        currentURL = nil
        pageTitle = ""
        loadError = nil
        crashed = false
    }

    func load(url: URL) {
        loadError = nil
        crashed = false
        currentURL = url
        guard let webView else {
            pendingURL = url
            pendingHTML = nil
            return
        }
        webView.load(URLRequest(url: url))
    }

    #if DEBUG
    /// Loads a self-contained HTML fixture for Mac evidence screenshots (`v2-W.png`).
    func loadFixtureHTML(_ html: String) {
        loadError = nil
        crashed = false
        isLoading = true
        guard let webView else {
            pendingHTML = (html, nil)
            pendingURL = nil
            return
        }
        webView.loadHTMLString(html, baseURL: nil)
    }
    #endif

    func approveNextFormResubmission(andLoad request: URLRequest) {
        approvedFormResubmission = true
        webView?.load(request)
    }

    func consumeApprovedFormResubmission() -> Bool {
        guard approvedFormResubmission else { return false }
        approvedFormResubmission = false
        return true
    }

    func goBack() {
        webView?.goBack()
    }

    func goForward() {
        webView?.goForward()
    }

    func stopLoading() {
        webView?.stopLoading()
        isLoading = false
    }

    func reload() {
        loadError = nil
        crashed = false
        if let webView {
            if webView.url != nil {
                webView.reload()
            } else if let currentURL {
                webView.load(URLRequest(url: currentURL))
            }
        }
    }

    func syncState(from webView: WKWebView) {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        isLoading = webView.isLoading
        if let url = webView.url {
            currentURL = url
        }
        pageTitle = webView.title ?? ""
        onNavigationStateChanged?()
    }

    func recordFailure(_ message: String) {
        isLoading = false
        loadError = message
    }

    func recordCrash() {
        isLoading = false
        crashed = true
        loadError = "This page stopped responding."
    }

    // MARK: - Comment Mode Locator & Native Snapshot (`SPEC-step3-4` §4 & §9.8)

    /// Queries element locator metadata and its viewport bounding rect at OUR overlay tap
    /// coordinates `(point.x, point.y)` using a one-time `nonce`. Never trusts page-supplied
    /// coordinates without validating them against OUR tap point.
    func lookupLocator(at point: CGPoint, nonce: String) async -> String? {
        await webView?.commentLocator(at: point, nonce: nonce)
    }

    /// Re-measures an already-picked element's bounding rect in `WKWebView` coordinates so the
    /// highlight stays pinned to the exact element after scrolling, reload, and rotation.
    func measureElementRect(selector: String) async -> CGRect? {
        guard let webView, !selector.isEmpty else { return nil }
        guard let selectorJSON = try? JSONEncoder().encode(selector),
              let selectorLiteral = String(data: selectorJSON, encoding: .utf8)
        else { return nil }
        let script = """
        (function() {
          try {
            var el = document.querySelector(\(selectorLiteral));
            if (!el || !el.getBoundingClientRect) return null;
            var r = el.getBoundingClientRect();
            return [r.left, r.top, r.width, r.height];
          } catch (_) {
            return null;
          }
        })()
        """
        do {
            guard let coords = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient) as? [NSNumber],
                  coords.count == 4
            else { return nil }
            let x = CGFloat(coords[0].doubleValue)
            let y = CGFloat(coords[1].doubleValue)
            let w = CGFloat(coords[2].doubleValue)
            let h = CGFloat(coords[3].doubleValue)
            guard x.isFinite, y.isFinite, w.isFinite, h.isFinite, w >= 4, h >= 4 else { return nil }
            return CGRect(x: x, y: y, width: w, height: h)
        } catch {
            return nil
        }
    }

    /// Captures a native screenshot cropped around OUR overlay rectangle (`SPEC-step3-4` §9.8).
    /// Never uses page-supplied canvas data or page-supplied coordinates.
    func captureNativeCrop(rect: CGRect) async -> Data? {
        guard let webView, webView.bounds.width > 0, webView.bounds.height > 0 else { return nil }
        let clamped = rect.intersection(webView.bounds)
        guard !clamped.isNull, clamped.width >= 8, clamped.height >= 8 else { return nil }
        let config = WKSnapshotConfiguration()
        config.rect = clamped
        config.afterScreenUpdates = false
        let image: UIImage? = await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: config) { image, _ in
                continuation.resume(returning: image)
            }
        }
        return image?.pngData()
    }

    var viewportSize: [Int] {
        guard let bounds = webView?.bounds, bounds.width > 0, bounds.height > 0 else {
            return [390, 844]
        }
        return [Int(bounds.width.rounded()), Int(bounds.height.rounded())]
    }
}

extension WKWebView {
    /// What the page has at `point` (in its own coordinates), as JSON for `CommentPickPayload.accept`.
    /// Runs apart from the page's own scripts. A page that hangs never answers.
    func commentLocator(at point: CGPoint, nonce: String) async -> String? {
        let x = Double(point.x)
        let y = Double(point.y)
        let escapedNonce = nonce.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        (function() {
          var el = document.elementFromPoint(\(x), \(y));
          if (!el) {
            return JSON.stringify({ nonce: "\(escapedNonce)", url_path: String(location.pathname || "/") });
          }
          function cssEscapeIdent(s) {
            return String(s).replace(/([^a-zA-Z0-9_-])/g, "\\\\$1");
          }
          function buildUniqueSelector(node) {
            if (node.id) {
              var byId = "#" + cssEscapeIdent(String(node.id).slice(0, 60));
              try {
                if (document.querySelectorAll(byId).length === 1) return byId;
              } catch (_) {}
            }
            var parts = [];
            var cur = node;
            while (cur && cur.nodeType === 1 && cur !== document.documentElement) {
              var tag = (cur.tagName || "div").toLowerCase();
              if (cur.id) {
                var idSel = "#" + cssEscapeIdent(String(cur.id).slice(0, 60));
                try {
                  if (document.querySelectorAll(idSel).length === 1) {
                    parts.unshift(idSel);
                    break;
                  }
                } catch (_) {}
              }
              var idx = 1;
              var sib = cur.previousElementSibling;
              while (sib) {
                if ((sib.tagName || "").toLowerCase() === tag) idx++;
                sib = sib.previousElementSibling;
              }
              parts.unshift(tag + ":nth-of-type(" + idx + ")");
              cur = cur.parentElement;
              if (parts.length >= 8) break;
            }
            return parts.join(" > ").slice(0, 200);
          }
          var role = el.getAttribute && el.getAttribute("role");
          if (!role) {
            var tag = (el.tagName || "").toLowerCase();
            if (tag === "button") role = "button";
            else if (tag === "a") role = "link";
            else if (tag === "img") role = "img";
            else if (tag === "input" || tag === "textarea") role = "textbox";
            else role = tag || "element";
          }
          var label = (el.getAttribute && (el.getAttribute("aria-label") || el.getAttribute("alt")))
            || (el.innerText || el.textContent || "").trim();
          var excerpt = (el.innerText || el.textContent || "").trim();
          var r = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
          var rect = r ? [r.left, r.top, r.width, r.height] : null;
          return JSON.stringify({
            nonce: "\(escapedNonce)",
            selector: buildUniqueSelector(el),
            role: String(role || "").slice(0, 40),
            label: String(label || "").slice(0, 80),
            text_excerpt: String(excerpt || "").slice(0, 120),
            url_path: String(location.pathname || "/").slice(0, 256),
            rect: rect
          });
        })()
        """
        do {
            let result = try await evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
            return result as? String
        } catch {
            return nil
        }
    }
}

/// Clean-profile `WKWebView` wrapper (`WKWebsiteDataStore.nonPersistent()`).
struct LiveBrowserWebView: UIViewRepresentable {
    let controller: LiveBrowserWebViewController
    /// When set, external navigations outside this loopback port are flagged instead of followed silently.
    var pinnedLoopbackPort: UInt16? = nil
    var onExternalNavigationAttempt: ((URL) -> Void)? = nil
    var onFormResubmissionAttempt: ((URLRequest) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(
            controller: controller,
            pinnedLoopbackPort: pinnedLoopbackPort,
            onExternalNavigationAttempt: onExternalNavigationAttempt,
            onFormResubmissionAttempt: onFormResubmissionAttempt
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Clean profile: completely separate from Safari and the app's own storage.
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.allowsInlineMediaPlayback = true
        // Zero WKScriptMessageHandlers: window.webkit.messageHandlers stays empty.

        let webView = PanelWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = false
        // Pages without an explicit background colour draw on a white canvas with dark text
        // in dark mode, matching standard browsers.
        webView.isOpaque = true
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white
        webView.underPageBackgroundColor = .white
        context.coordinator.observeWebView(webView)
        context.coordinator.observeScrollView(webView.scrollView)
        #if DEBUG
        SnapshotStress.track(webView)
        #endif
        controller.attach(webView)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.pinnedLoopbackPort = pinnedLoopbackPort
        context.coordinator.onExternalNavigationAttempt = onExternalNavigationAttempt
        context.coordinator.onFormResubmissionAttempt = onFormResubmissionAttempt
        (uiView as? PanelWebView)?.onEscape = context.environment.panelEscape
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let controller: LiveBrowserWebViewController
        var pinnedLoopbackPort: UInt16?
        var onExternalNavigationAttempt: ((URL) -> Void)?
        var onFormResubmissionAttempt: ((URLRequest) -> Void)?
        private var scrollOffsetObs: NSKeyValueObservation?
        private var zoomScaleObs: NSKeyValueObservation?
        private var urlObs: NSKeyValueObservation?
        private var canGoBackObs: NSKeyValueObservation?
        private var canGoForwardObs: NSKeyValueObservation?
        private var isLoadingObs: NSKeyValueObservation?
        private var titleObs: NSKeyValueObservation?

        init(
            controller: LiveBrowserWebViewController,
            pinnedLoopbackPort: UInt16?,
            onExternalNavigationAttempt: ((URL) -> Void)?,
            onFormResubmissionAttempt: ((URLRequest) -> Void)?
        ) {
            self.controller = controller
            self.pinnedLoopbackPort = pinnedLoopbackPort
            self.onExternalNavigationAttempt = onExternalNavigationAttempt
            self.onFormResubmissionAttempt = onFormResubmissionAttempt
        }

        func observeWebView(_ webView: WKWebView) {
            let sync: (WKWebView) -> Void = { [weak self] wv in
                guard let controller = self?.controller else { return }
                Task { @MainActor in
                    controller.syncState(from: wv)
                }
            }
            urlObs = webView.observe(\.url, options: [.new]) { wv, _ in sync(wv) }
            canGoBackObs = webView.observe(\.canGoBack, options: [.new]) { wv, _ in sync(wv) }
            canGoForwardObs = webView.observe(\.canGoForward, options: [.new]) { wv, _ in sync(wv) }
            isLoadingObs = webView.observe(\.isLoading, options: [.new]) { wv, _ in sync(wv) }
            titleObs = webView.observe(\.title, options: [.new]) { wv, _ in sync(wv) }
        }

        func observeScrollView(_ scrollView: UIScrollView) {
            scrollOffsetObs = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                guard let controller = self?.controller else { return }
                Task { @MainActor in
                    controller.notifyViewportChanged()
                }
            }
            zoomScaleObs = scrollView.observe(\.zoomScale, options: [.new]) { [weak self] _, _ in
                guard let controller = self?.controller else { return }
                Task { @MainActor in
                    controller.notifyViewportChanged()
                }
            }
        }

        // MARK: - Permissions (denied by default)

        func webView(
            _ webView: WKWebView,
            requestMediaCapturePermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo,
            type: WKMediaCaptureType,
            decisionHandler: @escaping (WKPermissionDecision) -> Void
        ) {
            decisionHandler(.deny)
        }

        func webView(
            _ webView: WKWebView,
            requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo,
            decisionHandler: @escaping (WKPermissionDecision) -> Void
        ) {
            decisionHandler(.deny)
        }

        // MARK: - Popup Veto (`window.open` / `target="_blank"`)

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            // Never allow uncontrolled popup storms; only load user-initiated http(s) link taps in-place.
            if navigationAction.navigationType == .linkActivated,
               let url = navigationAction.request.url,
               Self.isAllowedScheme(url) {
                webView.load(navigationAction.request)
            }
            return nil
        }

        // MARK: - Navigation Policy

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "about" && url.absoluteString.lowercased().hasPrefix("about:blank") {
                decisionHandler(.allow)
                return
            }
            guard Self.isAllowedScheme(url) else {
                decisionHandler(.cancel)
                return
            }
            // Never re-send a POST form on Reload or Back without asking the user first.
            if navigationAction.targetFrame?.isMainFrame == true {
                let isFormResubmitted = (navigationAction.navigationType == .formResubmitted)
                let isReloadOrBackForward = (navigationAction.navigationType == .reload || navigationAction.navigationType == .backForward)
                if SiteNavigationPolicy.requiresFormResubmissionConfirmation(
                    isFormResubmitted: isFormResubmitted,
                    isReloadOrBackForward: isReloadOrBackForward,
                    httpMethod: navigationAction.request.httpMethod
                ) {
                    let alreadyApproved = MainActor.assumeIsolated {
                        controller.consumeApprovedFormResubmission()
                    }
                    if !alreadyApproved {
                        decisionHandler(.cancel)
                        let request = navigationAction.request
                        let handler = onFormResubmissionAttempt
                        Task { @MainActor in
                            handler?(request)
                        }
                        return
                    }
                }
            }

            // If pinned to a local agent site's loopback port, do not silently follow main-frame
            // navigation to a different origin (surface it to the user instead), and cancel
            // subframe navigations targeting any other loopback host/port.
            if let pinnedPort = pinnedLoopbackPort {
                let host = url.host?.lowercased() ?? ""
                let port = url.port ?? (scheme == "https" ? 443 : 80)
                let isPinnedOrigin = (host == "127.0.0.1" && UInt16(exactly: port) == pinnedPort)
                if !isPinnedOrigin {
                    if navigationAction.targetFrame?.isMainFrame == true {
                        decisionHandler(.cancel)
                        let handler = onExternalNavigationAttempt
                        Task { @MainActor in
                            handler?(url)
                        }
                        return
                    } else if Self.isLoopbackHost(host) {
                        decisionHandler(.cancel)
                        return
                    }
                }
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Task { @MainActor in
                controller.syncState(from: webView)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                controller.syncState(from: webView)
                controller.notifyViewportChanged()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
            liveBrowserWebLog.warning("WKWebView didFail: \(String(describing: error), privacy: .public)")
            let msg = ChatFileLoadError.plainMessage(for: error, fallback: "This page couldn't be loaded.")
            Task { @MainActor in
                controller.recordFailure(msg)
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
            if nsErr.domain == "WebKitErrorDomain" && nsErr.code == 102 { return }
            liveBrowserWebLog.warning("WKWebView didFailProvisionalNavigation: \(String(describing: error), privacy: .public)")
            let msg = ChatFileLoadError.plainMessage(for: error, fallback: "This page couldn't be loaded.")
            Task { @MainActor in
                controller.recordFailure(msg)
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            Task { @MainActor in
                controller.recordCrash()
            }
        }

        static func isAllowedScheme(_ url: URL) -> Bool {
            guard let scheme = url.scheme?.lowercased() else { return false }
            return scheme == "http" || scheme == "https"
        }

        static func isLoopbackHost(_ host: String) -> Bool {
            let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return normalized == "127.0.0.1"
                || normalized == "localhost"
                || normalized.hasSuffix(".localhost")
                || normalized == "::1"
                || normalized == "0.0.0.0"
        }
    }
}
