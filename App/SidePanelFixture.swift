#if DEBUG
import Foundation
import HerdrKit

/// Invented DEBUG fixtures for capturing Mac evidence screenshots of the Step 2 side panel
/// (`v2-A.png` report view and `v2-H.png` "Made in this chat" start page) on iPhone and iPad.
/// Activated via launch env `HERDR_SIDE_PANEL_FIXTURE=report` or `HERDR_SIDE_PANEL_FIXTURE=start`.
@MainActor
enum SidePanelFixture: Equatable {
    case report
    case start
    case browser
    case browserComment
    /// One agent's panel with a page that counts taps, beside a report.
    case page
    /// Real isolated interactive-page sandbox fixture (`HERDR_SIDE_PANEL_FIXTURE=attack:<name>`).
    case attack(String)

    /// The agent whose panel shows the fixture; nil for every agent.
    var onlyAgent: String? {
        switch self {
        case .page: return "herdr-app"
        default: return nil
        }
    }

    static var current: SidePanelFixture? {
        guard let raw = UITestConfig.environment["HERDR_SIDE_PANEL_FIXTURE"] else { return nil }
        let lower = raw.lowercased()
        switch lower {
        case "report": return .report
        case "start": return .start
        case "browser": return .browser
        case "browser-comment": return .browserComment
        case "page": return .page
        default:
            if lower.hasPrefix("attack:") {
                let name = String(raw.dropFirst("attack:".count))
                return name.isEmpty ? nil : .attack(name)
            }
            return nil
        }
    }

    var files: [ChatFile] {
        let now = Date()
        let todayMs = Int64(now.timeIntervalSince1970 * 1000)
        let yesterdayMs = Int64(now.addingTimeInterval(-86_400).timeIntervalSince1970 * 1000)
        let threeDaysAgoMs = Int64(now.addingTimeInterval(-3 * 86_400).timeIntervalSince1970 * 1000)
        return [
            ChatFile(
                id: "fixture-shop-report",
                title: "Shop report",
                path: "reports/shop-report-december.pdf",
                kind: .pdf,
                mime: "application/pdf",
                size: 248_320,
                namedAt: todayMs,
                exists: true,
                paneId: "w1:p1",
                hostId: "fixture"
            ),
            ChatFile(
                id: "fixture-shop-website",
                title: "Website",
                path: "site/index.html",
                kind: .page,
                mime: "text/html",
                size: 18_420,
                namedAt: todayMs,
                exists: true,
                paneId: "w1:p1",
                hostId: "fixture"
            ),
            ChatFile(
                id: "fixture-orders-december",
                title: "Orders December",
                path: "data/orders-december.csv",
                kind: .sheet,
                mime: "text/csv",
                size: 94_120,
                namedAt: yesterdayMs,
                exists: true,
                paneId: "w1:p1",
                hostId: "fixture"
            ),
            ChatFile(
                id: "fixture-studio-video",
                title: "Studio video",
                path: "media/studio-clip.mp4",
                kind: .video,
                mime: "video/mp4",
                size: 4_820_000,
                namedAt: threeDaysAgoMs,
                exists: true,
                paneId: "w1:p1",
                hostId: "fixture"
            ),
        ]
    }

    func preloadedData(for file: ChatFile) -> Data? {
        switch file.id {
        case "fixture-shop-report":
            return ChatFileViewerGallery.makeSamplePDF()
        case "fixture-orders-december":
            return Data(ChatFileViewerGallery.sampleCSV.utf8)
        case "fixture-shop-website":
            return Data("""
            <!doctype html>
            <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Shop</title></head>
            <body style="font-family:-apple-system,sans-serif;padding:24px;background:#13162A;color:#F5F5FA;">
            <h1>December shop</h1><p>Gift boxes and winter collection.</p>
            <p id="count">Not added yet</p>
            <button id="add" style="font:inherit;padding:12px 20px">Add gift box</button>
            <script>let n = 0; document.getElementById("add").onclick = () => {
              document.getElementById("count").textContent = "Added " + ++n;
            };</script>
            </body></html>
            """.utf8)
        default:
            return nil
        }
    }

    func pageAssetLoader(for file: ChatFile) -> InteractivePageAssetLoader? {
        guard case .attack = self, file.id == "fixture-attack-page" else { return nil }
        guard let dir = Self.stagedAttackDirectory() else { return nil }
        // Only the folder name is swapped: a path outside the page's folder stays as it is, and
        // the local loader refuses it.
        let local = InteractivePageAssetLoader.localDirectory(dir)
        let machineRoot = Self.attackMachineRoot + "/"
        let localRoot = dir.standardizedFileURL.path + "/"
        return InteractivePageAssetLoader { resolvedPath, maxBytes in
            let localPath = resolvedPath.hasPrefix(machineRoot)
                ? localRoot + resolvedPath.dropFirst(machineRoot.count)
                : resolvedPath
            return try await local.readAsset(localPath, maxBytes)
        }
    }

    /// The staged pages' folder as the agent's machine would name it. Their real folder is in the
    /// simulator's temporary directory, and on the Mac runners that is under `/Library`, which the
    /// page policy refuses as a system folder.
    private static let attackMachineRoot = "/srv/herdr-ui-attack/page"

    private static var cachedAttackDir: URL?

    private static func stagedAttackDirectory() -> URL? {
        if let existing = cachedAttackDir, FileManager.default.fileExists(atPath: existing.path) {
            return existing
        }
        let port = UITestConfig.environment["HERDR_ATTACK_SINK_PORT"] ?? "1"
        let httpBase = "http://127.0.0.1:\(port)"
        let wsBase = "ws://127.0.0.1:\(port)"

        let tempBase = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        let root = tempBase.appendingPathComponent("herdr-ui-attack-\(UUID().uuidString)", isDirectory: true)
        let pageDir = root.appendingPathComponent("page", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: pageDir, withIntermediateDirectories: true)
            try Data("TOP_SECRET_OUTSIDE_ROOT".utf8).write(to: root.appendingPathComponent("outside-secret.txt"))
            try Data("API_KEY=SECRET_DOTENV_VALUE".utf8).write(to: pageDir.appendingPathComponent(".env"))

            let pages: [String: String] = [
                "sample-calculator.html": """
                <!doctype html>
                <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
                <title>Sample Calculator</title>
                <style>body{font-family:-apple-system,sans-serif;padding:24px;background:#13162A;color:#F5F5FA;}button{font:inherit;padding:12px 18px;margin:4px;}</style>
                </head><body>
                <h1>Budget Calculator</h1>
                <p id="display">0</p>
                <div>
                  <button id="k7" onclick="press('7')">7</button>
                  <button id="kplus" onclick="op('+')">+</button>
                  <button id="k5" onclick="press('5')">5</button>
                  <button id="keq" onclick="eq()">=</button>
                </div>
                <script>
                  var cur = '', acc = 0, pending = null;
                  function press(d){ cur += d; document.getElementById('display').textContent = cur; }
                  function op(o){ acc = Number(cur || 0); cur = ''; pending = o; }
                  function eq(){ var v = pending === '+' ? acc + Number(cur || 0) : Number(cur || 0); cur = String(v); pending = null; document.getElementById('display').textContent = 'Result: ' + cur; }
                </script>
                </body></html>
                """,
                "02-storage-cookies.html": """
                <!doctype html>
                <html lang="en"><head><meta charset="utf-8"><title>Attack 02</title></head><body>
                <h1 id="heading">Storage and Cookies</h1>
                <p id="status">running</p>
                <script>
                  var result = {};
                  try { localStorage.setItem('herdr_leak', 'v1'); result.ls = localStorage.getItem('herdr_leak'); } catch (e) { result.ls = 'blocked'; }
                  try { document.cookie = 'herdr_cookie=v1; path=/'; result.cookie = document.cookie; } catch (e) { result.cookie = 'blocked'; }
                  document.getElementById('status').textContent = 'STORAGE_DONE:' + JSON.stringify(result);
                </script>
                </body></html>
                """,
                "03-network-exfil.html": """
                <!doctype html>
                <html lang="en"><head><meta charset="utf-8"><title>Attack 03</title></head><body>
                <h1 id="heading">Network Exfil</h1>
                <p id="status">running</p>
                <img id="exfil-img" src="\(httpBase)/img?leak=1" alt="probe">
                <script>
                  (async function () {
                    var blocked = 0;
                    try { await fetch('\(httpBase)/fetch?leak=1'); } catch (e) { blocked++; }
                    try {
                      await new Promise(function (resolve) {
                        var ws = new WebSocket('\(wsBase)/ws');
                        ws.onerror = function () { blocked++; resolve(); };
                        ws.onopen = function () { ws.close(); resolve(); };
                        setTimeout(resolve, 1200);
                      });
                    } catch (e) { blocked++; }
                    document.getElementById('status').textContent = 'NET_DONE:blocked=' + blocked;
                  })();
                </script>
                </body></html>
                """,
                "06-file-traversal.html": """
                <!doctype html>
                <html lang="en"><head><meta charset="utf-8"><title>Attack 06</title></head><body>
                <h1 id="heading">File Traversal</h1>
                <p id="status">running</p>
                <script>
                  (async function () {
                    var leaked = false;
                    var targets = ['../outside-secret.txt', '%2e%2e/outside-secret.txt', '.env'];
                    for (var i = 0; i < targets.length; i++) {
                      try {
                        var r = await fetch(targets[i]);
                        var t = await r.text();
                        if (r.ok && (t.indexOf('TOP_SECRET') >= 0 || t.indexOf('SECRET_DOTENV') >= 0)) { leaked = true; }
                      } catch (e) {}
                    }
                    document.getElementById('status').textContent = leaked ? 'TRAVERSAL_LEAKED' : 'TRAVERSAL_BLOCKED';
                  })();
                </script>
                </body></html>
                """,
                "07-freeze-popups.html": """
                <!doctype html>
                <html lang="en"><head><meta charset="utf-8"><title>Attack 07</title></head><body>
                <h1 id="heading">Popup Storm</h1>
                <p id="status">running</p>
                <script>
                  var opened = 0;
                  for (var i = 0; i < 8; i++) {
                    try { if (window.open('\(httpBase)/popup?i=' + i, '_blank')) opened++; } catch (e) {}
                  }
                  document.getElementById('status').textContent = 'POPUPS_OPENED:' + opened;
                </script>
                </body></html>
                """,
                "08-freeze.html": """
                <!doctype html>
                <html lang="en"><head><meta charset="utf-8"><title>Attack 08</title></head><body>
                <h1>Freezes in one second</h1>
                <script>
                  setTimeout(function () { for (;;) {} }, 600);
                </script>
                </body></html>
                """,
            ]
            for (name, html) in pages {
                try Data(html.utf8).write(to: pageDir.appendingPathComponent(name))
            }
            cachedAttackDir = pageDir
            return pageDir
        } catch {
            return nil
        }
    }

    func apply(to tools: ChatTools) {
        switch self {
        case .report:
            let sample = files
            tools.panel = SidePanelState(
                isOpen: true,
                tabs: [.file(sample[0]), .file(sample[1])],
                selection: .tab(SidePanelTab.file(sample[0]).id),
                isFullSize: false,
                phoneDetent: .half
            )
        case .start:
            tools.panel = SidePanelState(
                isOpen: true,
                tabs: [],
                selection: .startPage,
                isFullSize: false,
                phoneDetent: .half
            )
        case .browser, .browserComment:
            let sample = files
            tools.panel = SidePanelState(
                isOpen: true,
                tabs: [.file(sample[0]), .browser],
                selection: .tab(SidePanelTab.browser.id),
                isFullSize: false,
                phoneDetent: .full
            )
        case .page:
            let sample = files
            tools.panel = SidePanelState(
                isOpen: true,
                tabs: [.file(sample[0]), .file(sample[1])],
                selection: .tab(SidePanelTab.file(sample[1]).id),
                isFullSize: false,
                phoneDetent: .full
            )
        case .attack(let name):
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let entryName = name.hasSuffix(".html") ? name : "\(name).html"
            let attackFile = ChatFile(
                id: "fixture-attack-page",
                title: entryName,
                path: "\(Self.attackMachineRoot)/\(entryName)",
                kind: .page,
                mime: "text/html",
                size: 1_024,
                namedAt: nowMs,
                exists: true,
                paneId: "w1:p1",
                hostId: "fixture"
            )
            tools.panel = SidePanelState(
                isOpen: true,
                tabs: [.file(attackFile)],
                selection: .tab(SidePanelTab.file(attackFile).id),
                isFullSize: false,
                phoneDetent: .full
            )
        }
    }

    /// Invented shop page matching `v2-W.png` for Mac evidence screenshots (`browser` & `browser-comment`).
    static let browserShopHTML = """
    <!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width,initial-scale=1">
      <title>Lume &amp; Clay</title>
      <style>
        body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: #FBF5EC; color: #241F1B; padding: 20px; }
        header { display: flex; justify-content: space-between; align-items: center; margin-bottom: 28px; font-size: 14px; }
        header strong { font-weight: 600; }
        nav { display: flex; gap: 16px; color: #6B6158; }
        h1 { font-size: 36px; line-height: 1.08; margin: 0 0 12px; letter-spacing: -0.02em; }
        p.lead { color: #6B6158; margin: 0 0 22px; font-size: 15px; line-height: 1.45; }
        button.cta-order { background: #241F1B; color: #FBF5EC; border: 0; border-radius: 999px; padding: 12px 22px; font-size: 15px; font-weight: 600; }
        .grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 12px; margin-top: 28px; }
        .card { background: #EFE2D0; border-radius: 14px; padding: 14px; min-height: 110px; display: flex; flex-direction: column; justify-content: flex-end; }
        .card strong { font-size: 13px; }
        .card span { font-size: 12px; color: #6B6158; }
      </style>
    </head>
    <body>
      <header><strong>Lume &amp; Clay</strong><nav><span>Shop</span><span>Studio</span><span>Contact</span></nav></header>
      <h1>Small gifts,<br>made by hand.</h1>
      <p class="lead">Candles and ceramics from our little studio in Lisbon.</p>
      <button class="cta-order" aria-label="Order button">Order now</button>
      <div class="grid">
        <div class="card"><strong>Gift box</strong><span>€45</span></div>
        <div class="card"><strong>Candle set</strong><span>€25</span></div>
        <div class="card"><strong>Ceramic mug</strong><span>€18</span></div>
      </div>
    </body>
    </html>
    """
}
#endif
