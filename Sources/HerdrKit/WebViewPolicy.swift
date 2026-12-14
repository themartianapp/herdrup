import Foundation

/// Security policy for rendering a RECEIVED web document (HTML / SVG) in-app.
///
/// A gram attachment can be authored by anyone, so a rendered one gets no script by
/// default and cannot LOAD anything over the network. The load block is expressed as
/// a WebKit content-rule-list: every network scheme is blocked, while the inline
/// document itself and `data:` URIs (already inline in the file) are untouched, so
/// embedded images and styles still render.
///
/// The document is loaded at `documentBaseURL`, an `https` address on the reserved
/// `.invalid` domain (RFC 6761: it never resolves). An `https` origin makes the page a
/// SECURE CONTEXT, which WebGPU, `crypto.subtle` and other modern APIs require; with no
/// base URL the page was `about:blank` with an opaque origin and those APIs were
/// missing. The one rule exception lets exactly that address load as the main
/// document; every fetch, subresource or frame to it is still blocked (and a frame is
/// refused by the navigation delegate before that).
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
    /// block for one load only: `documentBaseURL` exactly, as a document, which is the
    /// viewer's own main-frame load of the file.
    public static let blockNetworkRuleListJSON = """
    [
      {"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^ftps?://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^file:"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^blob:"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https://gram-preview\\\\.invalid/$","resource-type":["document"]},"action":{"type":"ignore-previous-rules"}}
    ]
    """

    /// The network schemes the rule list is required to block, for tests + docs.
    public static let blockedSchemes = ["http", "https", "ws", "wss", "ftp", "ftps", "file", "blob"]

    /// Schemes that must remain loadable, or the viewer goes blank / loses inline
    /// assets: the inline document itself and `data:` URIs.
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
}
