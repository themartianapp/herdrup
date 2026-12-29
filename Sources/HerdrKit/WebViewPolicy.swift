import Foundation

/// Security policy for rendering a RECEIVED web document (HTML / SVG) in-app.
///
/// A gram attachment can be authored by anyone, so a rendered one gets no script by
/// default and cannot LOAD anything over the network. The load block is expressed as
/// a WebKit content-rule-list: every network scheme is blocked, while inline frame
/// sources (`about:`) and `data:` URIs (already inline in the file) are untouched, so
/// embedded images and styles still render.
///
/// The document is loaded at `documentBaseURL`, an `https` address on the reserved
/// `.invalid` domain (RFC 6761: it never resolves). An `https` origin makes the page a
/// SECURE CONTEXT, which WebGPU, `crypto.subtle` and other modern APIs require; with no
/// base URL the page was `about:blank` with an opaque origin and those APIs were
/// missing. The document itself matches the `https` block rule; the one exception,
/// last in the list, lets exactly that address through as the TOP frame's document.
/// Every fetch, subresource or frame to it stays blocked by the rules, and a frame is
/// also refused by the navigation delegate (`allowsInlineFrameLoad`).
///
/// WHAT THIS IS NOT: a content rule matches URL loads, so it stops fetch, XHR,
/// beacons and subresources — everything a script-less document can attempt, which is
/// why the block is absolute while script is off. It does not inspect egress that
/// never presents a URL to the loader, `RTCPeerConnection` ICE gathering being the
/// obvious one. So with script turned on (see `javaScriptEnabled(in:)`) a determined
/// document may still be able to SIGNAL out. What it can signal is bounded by the
/// origin: the document's origin is an address that exists nowhere, in a website data
/// store that is not kept (`nonPersistent`), so it reaches no app data, no other origin
/// and no cookies — its own payload, the reader's IP and the time they opened it, which
/// is a read receipt rather than data theft.
///
/// Lives in HerdrKit so the rule list is unit-tested on Linux; the app compiles it
/// into a `WKContentRuleList` and attaches it to the viewer's WebView. This replaces
/// the old `HtmlSandbox` srcdoc-iframe wrapper, whose CSS/CSP combination rendered a
/// blank screen in QuickLook (issue #92).
public enum WebViewPolicy {

    /// Where the viewer loads a document (see the type doc): `https`, so the page is a
    /// secure context, on a domain that can never resolve.
    public static let documentBaseURL = URL(string: "https://gram-preview.invalid/")!

    /// A WebKit content-rule-list (JSON) that blocks every network scheme. Kept as
    /// per-scheme literal-prefix rules (not one big alternation) to stay well inside
    /// the content-blocker url-filter's supported syntax, and deliberately does NOT
    /// match `about:` or `data:` (inline frames and assets). The LAST rule lifts the
    /// block for one load only: `documentBaseURL` exactly, as the top frame's document,
    /// which is the viewer's own load of the file. The address is spelled out (not built
    /// with `NSRegularExpression.escapedPattern`, whose `\/` escapes WebKit's url-filter
    /// subset may refuse, failing the viewer closed); `WebViewPolicyTests` checks the
    /// filter matches `documentBaseURL` and nothing near it.
    public static let blockNetworkRuleListJSON = """
    [
      {"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^ftps?://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^file:"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^blob:"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https://gram-preview\\\\.invalid/$","resource-type":["document"],"load-context":["top-frame"]},"action":{"type":"ignore-previous-rules"}}
    ]
    """

    /// The network schemes the rule list is required to block, for tests + docs.
    public static let blockedSchemes = ["http", "https", "ws", "wss", "ftp", "ftps", "file", "blob"]

    /// Schemes that must remain loadable, or the viewer goes blank / loses inline
    /// assets: inline frame sources and `data:` URIs.
    public static let allowedInlineURLs = ["about:blank", "data:text/html,hi", "data:image/png;base64,AAAA"]

    /// Whether the viewer may let a frame INSIDE the document (an `<iframe>`, never the
    /// main frame) load `url`, when WebKit asks the navigation delegate. Only inline
    /// sources qualify: `about:srcdoc` (an `<iframe srcdoc>`), `about:blank` (with any
    /// query, as HTML defines it) and `data:`. Their content is already in the file, and
    /// the network rule list still applies inside the frame. This decides loads only:
    /// WebKit runs a `javascript:` URL as script without asking the delegate, so the
    /// JavaScript switch governs those, as it governs the page's own scripts.
    public static func allowsInlineFrameLoad(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "data" { return true }
        guard scheme == "about" else { return false }
        let page = url.absoluteString.lowercased().split(separator: "#", maxSplits: 1,
                                                         omittingEmptySubsequences: false)[0]
        if page == "about:srcdoc" { return true }
        return page.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
            == "about:blank"
    }

    /// `UserDefaults` key behind the Settings switch that lets a previewed document run
    /// script. Lives here beside the rest of the viewer's policy so the app's
    /// `@AppStorage` and this default cannot drift apart.
    public static let javaScriptDefaultsKey = "previews.javascript"

    /// Whether a previewed document may run script. ABSENT MEANS OFF: a reader who has
    /// never opened Settings gets the safe rendering, and `UserDefaults.bool(forKey:)`
    /// already answers false for a missing key — this exists so the default is a tested
    /// contract rather than an implicit one.
    public static func javaScriptEnabled(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: javaScriptDefaultsKey)
    }

    /// True when an HTML document contains a `<script>` element (outside HTML comments).
    /// Used by no-script HTML previews to show a one-line notice above the page without
    /// guessing whether the document renders visible content on its own.
    public static func hasScriptTag(_ html: String) -> Bool {
        let withoutComments = html.replacingOccurrences(
            of: #"<!--[\s\S]*?-->"#,
            with: "",
            options: [.regularExpression]
        )
        return withoutComments.range(of: #"<script\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: - Interactive Agent Pages (Step 3, herdrup#1552)

    /// Per-token WebKit content-rule-list JSON for an interactive agent page loaded at
    /// `herdrup-page://<token>/...`.
    ///
    /// Fail-closed: returns `nil` if `token` is not a valid 128-bit lowercase hex token.
    /// Blocks every network scheme (`http`, `https`, `ws`, `wss`, `ftp`, `ftps`, `file`)
    /// AND blocks every `herdrup-page://` origin EXCEPT the page's own `<token>`, so one
    /// page cannot read sibling assets from another open page. `data:` and `blob:` stay
    /// untouched for inline assets and worker-free script/media blobs permitted by CSP.
    public static func interactivePageRuleListJSON(token: String) -> String? {
        guard InteractivePageToken.isValid(token) else { return nil }
        return """
        [
          {"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},
          {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},
          {"trigger":{"url-filter":"^ftps?://"},"action":{"type":"block"}},
          {"trigger":{"url-filter":"^file:"},"action":{"type":"block"}},
          {"trigger":{"url-filter":"^herdrup-page://"},"action":{"type":"block"}},
          {"trigger":{"url-filter":"^herdrup-page://\(token)/"},"action":{"type":"ignore-previous-rules"}}
        ]
        """
    }

    /// Strict Content-Security-Policy for an interactive agent page served on its
    /// per-token `herdrup-page://<token>` origin (SPEC-step3-4 §2 & §8.1).
    ///
    /// Returns `nil` if `token` is invalid.
    public static func interactivePageCSP(token: String) -> String? {
        guard let origin = InteractivePagePolicy.origin(token: token) else { return nil }
        return [
            "default-src 'none'",
            "script-src \(origin) 'unsafe-inline' blob:",
            "style-src \(origin) 'unsafe-inline'",
            "img-src \(origin) data: blob:",
            "font-src \(origin) data:",
            "media-src \(origin) data: blob:",
            "connect-src 'none'",
            "frame-src 'none'",
            "worker-src 'none'",
            "object-src 'none'",
            "base-uri 'none'",
            "form-action 'none'",
            "webrtc 'block'",
        ].joined(separator: "; ")
    }

    /// Security response headers attached to every `herdrup-page://<token>/...` response
    /// (SPEC-step3-4 §2 & §8.1).
    public static func interactivePageHeaders(
        token: String,
        mimeType: String,
        contentLength: Int
    ) -> [String: String]? {
        guard let csp = interactivePageCSP(token: token), contentLength >= 0 else { return nil }
        let contentType: String
        if mimeType.hasPrefix("text/")
            || mimeType == "application/javascript"
            || mimeType == "application/json"
            || mimeType == "image/svg+xml"
        {
            contentType = "\(mimeType); charset=utf-8"
        } else {
            contentType = mimeType
        }
        return [
            "Content-Type": contentType,
            "Content-Length": String(contentLength),
            "Content-Security-Policy": csp,
            "X-Content-Type-Options": "nosniff",
            "Referrer-Policy": "no-referrer",
            "X-DNS-Prefetch-Control": "off",
            "Permissions-Policy": "camera=(), microphone=(), geolocation=(), display-capture=(), usb=(), serial=(), bluetooth=(), payment=()",
            "Cross-Origin-Resource-Policy": "same-origin",
            "Cache-Control": "no-store",
        ]
    }

    /// Pre-load script injected at document start in all frames of an interactive page
    /// (SPEC-step3-4 §8.1 & §9.1).
    ///
    /// Removes `RTCPeerConnection` / `webkitRTCPeerConnection` / `mozRTCPeerConnection` /
    /// `RTCDataChannel` / `RTCSessionDescription` / `RTCIceCandidate`, guards child-frame
    /// accessors (`contentWindow`, `contentDocument`, `window.frames`) so a script cannot
    /// grab a fresh constructor from a synchronously inserted `about:blank` iframe, and
    /// neuters `navigator.sendBeacon` and `window.open` as defence in depth.
    ///
    /// Known engine limitation (SPEC-step3-4 §9.1): iOS `WKWebView` exposes no public
    /// engine-level WebRTC kill switch (unlike WebKitGTK's `enable-webrtc = false` or
    /// WebView2's command-line flag), and `webrtc 'block'` in CSP is ignored by WebKit.
    /// A determined script may still reach a fresh child realm via indexed `window[0]` on
    /// an `innerHTML`-created `about:blank` iframe before child document-start scripts run.
    /// Because of this residual DNS/UDP signalling channel, the page handler strictly limits
    /// readable files to web-typed assets inside the page's own directory (no dotfiles, no
    /// secret names, no symlinks).
    public static let interactivePageHardeningScript = """
    (function(){
      'use strict';
      var blocked = [
        'RTCPeerConnection',
        'webkitRTCPeerConnection',
        'mozRTCPeerConnection',
        'RTCDataChannel',
        'RTCSessionDescription',
        'RTCIceCandidate'
      ];
      function stripWebRTC(win) {
        if (!win) return;
        for (var i = 0; i < blocked.length; i++) {
          try {
            Object.defineProperty(win, blocked[i], {
              value: undefined,
              writable: false,
              configurable: false
            });
          } catch (_) {}
        }
      }
      stripWebRTC(window);
      var frameProtos = [
        typeof HTMLIFrameElement !== 'undefined' ? HTMLIFrameElement.prototype : null,
        typeof HTMLFrameElement !== 'undefined' ? HTMLFrameElement.prototype : null,
        typeof HTMLObjectElement !== 'undefined' ? HTMLObjectElement.prototype : null
      ];
      for (var p = 0; p < frameProtos.length; p++) {
        var proto = frameProtos[p];
        if (!proto) continue;
        try {
          Object.defineProperty(proto, 'contentWindow', {
            get: function() { return null; },
            configurable: false
          });
        } catch (_) {}
        try {
          Object.defineProperty(proto, 'contentDocument', {
            get: function() { return null; },
            configurable: false
          });
        } catch (_) {}
      }
      try {
        Object.defineProperty(window, 'frames', {
          get: function() { return Object.freeze([]); },
          configurable: false
        });
      } catch (_) {}
      try {
        Object.defineProperty(window, 'open', {
          value: function() { return null; },
          writable: false,
          configurable: false
        });
      } catch (_) {}
      try {
        if (window.navigator) {
          Object.defineProperty(window.navigator, 'sendBeacon', {
            value: function() { return false; },
            writable: false,
            configurable: false
          });
        }
      } catch (_) {}
    })();
    """
}
