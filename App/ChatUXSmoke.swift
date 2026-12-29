#if DEBUG
import Foundation
import HerdrKit

@MainActor
enum ChatUXSmoke {
    static let document = "Reports/Release.md"
    static let htmlDocument = "Preview.html"
    static let releaseGramID = "ux-gram-release"

    private static let htmlPreviewData = Data("""
        <!doctype html>
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1"></head>
        <body><h1>Interactive Preview</h1><p>Browser controls appear only for HTML.</p></body>
        </html>
        """.utf8)

    private static let releaseNotesData = Data("""
        # Release notes

        **Conversation tools** are ready to try.

        ## On the inner display
        Keep your conversation on the left. Tap a file in a reply to read it alongside the chat.

        ## On the cover
        The document takes the whole pane. Close it to return to the same draft.
        """.utf8)

    /// 1x1 dark PNG for the smoke image thumbnail fixture.
    private static let smokePNGData = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==") ?? Data()

    /// ~2 min of valid silent MPEG-1 Layer 3 frames (44.1 kHz, 32 kbps, 104 bytes/frame)
    /// for testing inline media playback in Preview and QuickLook fallback on iPhone:
    /// long enough to stay playing through XCUITest queries and screenshot capture before
    /// the test taps Pause, also on an overloaded Mac (10 s ran out there).
    private static let smokeMP3Data: Data = {
        var frame = Data([0xFF, 0xFB, 0x10, 0x00])
        frame.append(Data(repeating: 0, count: 100))
        let frames = 4_600
        var out = Data()
        out.reserveCapacity(frame.count * frames)
        for _ in 0..<frames { out.append(frame) }
        return out
    }()

    /// 5 s valid 16x16 H.264 baseline MP4 (`-movflags +faststart`, 1,555 bytes).
    /// Appended with a trailing ISO-BMFF `free` box to reach 34 MiB (> old 32 MiB cap)
    /// without changing `moov`/`stco` offsets or holding 34 MiB in memory.
    static let largeVideoGramID = "ux-gram-large-video"
    static let largeVideoName = "Videos/Demo.mp4"
    static let largeVideoSize = 34 * 1024 * 1024

    private static let smokeMP4Prefix: Data = {
        let base = Data(base64Encoded:
            "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAM3bW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAE4gAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAmF0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAE4gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAABAAAAAQAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAABOIAAAAAAABAAAAAAHZbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAABQABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABhG1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAURzdGJsAAAAuHN0c2QAAAAAAAAAAQAAAKhhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAABAAEABIAAAASAAAAAAAAAABFUxhdmM2MC4zMS4xMDIgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAALmF2Y0MBQsAK/+EAFmdCwArZHsBEAAADAAQAAAMACDxImSABAAVoy4PLIAAAABBwYXNwAAAAAQAAAAEAAAAUYnRydAAAAAAAAARGAAAERgAAABhzdHRzAAAAAAAAAAEAAAAFAABAAAAAABRzdHNzAAAAAAAAAAEAAAABAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAAFAAAAAQAAAChzdHN6AAAAAAAAAAAAAAAFAAAChgAAAAoAAAAKAAAACQAAAAkAAAAUc3RjbwAAAAAAAAABAAADZwAAAGJ1ZHRhAAAAWm1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAG1kaXJhcHBsAAAAAAAAAAAAAAAALWlsc3QAAAAlqXRvbwAAAB1kYXRhAAAAAQAAAABMYXZmNjAuMTYuMTAwAAAACGZyZWUAAAK0bWRhdAAAAnAGBf//bNxF6b3m2Ui3lizYINkj7u94MjY0IC0gY29yZSAxNjQgcjMxMDggMzFlMTlmOSAtIEguMjY0L01QRUctNCBBVkMgY29kZWMgLSBDb3B5bGVmdCAyMDAzLTIwMjMgLSBodHRwOi8vd3d3LnZpZGVvbGFuLm9yZy94MjY0Lmh0bWwgLSBvcHRpb25zOiBjYWJhYz0wIHJlZj0zIGRlYmxvY2s9MTowOjAgYW5hbHlzZT0weDE6MHgxMTEgbWU9aGV4IHN1Ym1lPTcgcHN5PTEgcHN5X3JkPTEuMDA6MC4wMCBtaXhlZF9yZWY9MSBtZV9yYW5nZT0xNiBjaHJvbWFfbWU9MSB0cmVsbGlzPTEgOHg4ZGN0PTAgY3FtPTAgZGVhZHpvbmU9MjEsMTEgZmFzdF9wc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9LTIgdGhyZWFkcz0xIGxvb2thaGVhZF90aHJlYWRzPTEgc2xpY2VkX3RocmVhZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNlZD0wIGJsdXJheV9jb21wYXQ9MCBjb25zdHJhaW5lZF9pbnRyYT0wIGJmcmFtZXM9MCB3ZWlnaHRwPTAga2V5aW50PTI1MCBrZXlpbnRfbWluPTEgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVzaD0wIHJjX2xvb2thaGVhZD00MCByYz1jcmYgbWJ0cmVlPTEgY3JmPTIzLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MToxLjAwAIAAAAAOZYiEBf///w9FAAFXn4AAAAAGQZo4C/qAAAAABkGaVAL+oAAAAAVBmmAW9QAAAAVBmoAV9Q=="
        ) ?? Data()
        let padSize = UInt32(largeVideoSize - base.count)
        var out = base
        var bigEndianSize = padSize.bigEndian
        withUnsafeBytes(of: &bigEndianSize) { out.append(contentsOf: $0) }
        out.append(contentsOf: [0x66, 0x72, 0x65, 0x65]) // "free"
        return out
    }()

    private static func largeVideoChunk(offset: Int, length: Int) -> Data {
        var chunk = Data(count: length)
        let prefixCount = smokeMP4Prefix.count
        if offset < prefixCount {
            let copyCount = min(length, prefixCount - offset)
            chunk.replaceSubrange(0..<copyCount, with: smokeMP4Prefix[offset..<(offset + copyCount)])
        }
        return chunk
    }

    static func file(_ path: String) -> Data? {
        guard UITestConfig.environment["HERDR_CHAT_UX_TOOLS"] == "1", path == document else { return nil }
        return releaseNotesData
    }

    /// The mock's counters and clock, once per configuration (`UITestConfig.cached`): a reused
    /// app's next test counts from the start and stamps from its own reset, as a fresh launch does.
    private final class Session {
        var responses = 0
        var nextShell = 20
        var shellPanes: [(paneID: String, label: String?, cwd: String?)]
        var recordedTerminalSends: [String] = []
        let timestamp = UInt64(Date().timeIntervalSince1970 * 1000)

        init() {
            if UITestConfig.environment["HERDR_CHAT_UX_SCOPED_TERMINALS"] == "1" {
                self.shellPanes = [
                    (paneID: "w9:p11", label: "Herdr Shell", cwd: "/root/herdr"),
                    (paneID: "w9:p12", label: "Subdir Shell", cwd: "/root/herdr/App"),
                    (paneID: "w9:p13", label: "Sibling Shell", cwd: "/root/herdrup-other"),
                    (paneID: "w9:p14", label: "Other Repo", cwd: "/root/gitmoot"),
                ]
            } else {
                self.shellPanes = []
            }
        }
    }
    private static var session: Session { UITestConfig.cached { Session() } }
    private static var timestamp: UInt64 { session.timestamp }
    static var recordedTerminalSends: [String] { session.recordedTerminalSends }
    static let terminalSendNotification = Notification.Name("ChatUXSmoke.terminalSend")

    private static func recordTerminalSend(_ entry: String) {
        session.recordedTerminalSends.append(entry)
        NotificationCenter.default.post(name: terminalSendNotification, object: nil)
    }

    static func reply(_ line: String) async -> String? {
        let environment = UITestConfig.environment
        guard environment["HERDR_CHAT_UX_SMOKE"] == "1" || environment["HERDR_CHAT_UX_TOOLS"] == "1" else { return nil }
        let request = ChatMockConversation.requestObject(line)
        let method = request["method"] as? String
        let id = request["id"] as? String ?? "smoke"
        let params = request["params"] as? [String: Any] ?? [:]

        if environment["HERDR_CHAT_UX_TOOLS"] == "1",
           let gramReply = await gramToolsReply(method: method, id: id, params: params) {
            return gramReply
        }

        guard environment["HERDR_CHAT_UX_SMOKE"] == "1" else { return nil }
        guard method == "agent.transcript" else { return nil }
        // A subagent's or a review's own conversation: the mock's, at once, without counting
        // as a refresh.
        if params["subagent"] != nil || params["review"] != nil {
            return ChatMockConversation.owner.transcript(id: id, params: params)
        }
        session.responses += 1
        if session.responses > 1 {
            try? await Task.sleep(for: .seconds(3))
            if UITestConfig.environment["HERDR_CHAT_UX_FAIL_REFRESH"] == "1" {
                return ChatMockConversation.error(id: id, code: "transcript_unavailable", message: "Smoke refresh unavailable")
            }
        }
        let original = ChatMockConversation.owner.transcript(id: id, params: params)
        guard params["before"] == nil,
              let response = try? JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any],
              var result = response["result"] as? [String: Any],
              var entries = result["entries"] as? [[String: Any]] else { return original }
        if environment["HERDR_CHAT_UX_LARGE"] == "1" {
            entries += largeTurns(endingBefore: timestamp)
        }
        let longSession = environment["HERDR_CHAT_UX_LONG_SESSION"] == "1"
        if longSession {
            entries += longSessionTurns(endingBefore: timestamp)
        }
        entries.append(["id": "ux-user", "kind": "user", "author": "owner",
                        "text": "Check typography and wrapped tables.", "ts_ms": timestamp])
        entries.append(["id": "ux-thought", "kind": "thinking",
                        "text": "**Check the table**\n\nUse *wrapped* cells and `literal` code.\n\n- Keep the caption\n- Preserve Unicode: café\n- Find literal `.*[x]` safely.", "ts_ms": timestamp + 1])
        entries.append(["id": "ux-reply", "kind": "reply", "final": true,
                        "text": "## Wrapped table\n\n| Metric | Description | Result |\n| --- | --- | --- |\n| Latency | A deliberately long description that must wrap within its column | +12% |\n| Unicode | café 東京 résumé | 42 |\n\nA complete fixture response.", "ts_ms": timestamp + 2])
        if UITestConfig.environment["HERDR_CHAT_UX_COPY"] == "1" {
            entries.append(["id": "ux-copy", "kind": "reply", "final": true,
                            "text": "Copy **this** reply, then *paste* it.\n\n```swift\nlet copied = true\nprint(copied)\n```",
                            "ts_ms": timestamp + 2])
        }
        // omp's theme colours (#550): steps with their tool names, headings, and code blocks
        // in known languages and in one the highlighter does not know.
        if UITestConfig.environment["HERDR_CHAT_UX_COLOURS"] == "1" {
            for (n, step) in [("read", "Reading the sort in AgentList.swift"), ("search", "Searching for scrollPosition"),
                              ("edit", "Anchoring the list on the visible row"), ("bash", "Running the scroll tests")].enumerated() {
                entries.append(["id": "ux-colours-s\(n)", "kind": "step", "tool": step.0, "intent": step.1, "status": "ok",
                                "ts_ms": timestamp + 2])
            }
            entries.append(["id": "ux-colours", "kind": "reply", "final": true, "ts_ms": timestamp + 2, "text": """
                ## Why the list jumps

                The re-sort moves the row under your finger.

                ```swift
                // Keep the visible row anchored
                func resort(_ rows: [Row]) -> [Row] {
                    let name = "herdr", limit = 42
                    return rows.sorted { $0.rank < $1.rank }
                }
                ```

                ### Check it

                ```bash
                # Run the scroll tests
                git status --short | wc -l
                echo "done"
                ```

                ```text
                plain notes stay plain: "quoted" 42
                ```
                """])
        }
        // A diagram reply (#523 item 1), only when a test asks for it: its row grows once the
        // offscreen renderer finishes, which the tail and history-position tests must not see.
        if UITestConfig.environment["HERDR_CHAT_UX_MERMAID"] == "1" {
            entries.append(["id": "ux-mermaid", "kind": "reply", "final": true,
                            "text": "Here is the flow:\n\n```mermaid\ngraph TD\n  A[Request] --> B{Cached?}\n  B -->|yes| C[Show image]\n  B -->|no| D[Render offscreen]\n  D --> C\n```\n\nThat is the whole pipeline.", "ts_ms": timestamp + 2])
        }
        // The owner's ```svg block (round 4), drawn as an image, then a broken one that must
        // stay code. Only when a test asks: its row grows once the renderer finishes.
        if UITestConfig.environment["HERDR_CHAT_UX_SVG"] == "1" {
            entries.append(["id": "ux-svg", "kind": "reply", "final": true,
                            "text": "The discovery board:\n\n```svg\n\(ownerSVG)\n```\n\nAnd a broken one:\n\n```svg\n<svg viewBox=\"0 0 10 10\"><rect width=\"4\"></svg>\n```",
                            "ts_ms": timestamp + 2])
        }
        if environment["HERDR_CHAT_UX_TOOLS"] == "1" {
            entries.append(["id": "ux-tools", "kind": "reply", "final": true,
                            "text": "Updated `Sources/Layout.swift` and `Preview.html`.\n\n\(document)",
                            "ts_ms": timestamp + 3])
        }
        // Presentation-only tests hold the transcript; refresh/streaming tests keep updates.
        if session.responses > 1, !longSession, environment["HERDR_CHAT_UX_STATIC"] != "1" {
            entries.append(["id": "ux-incoming", "kind": "reply", "final": true,
                            "text": "Incoming café update after refresh.", "ts_ms": timestamp + 3])
            entries.append(["id": "ux-incoming-later", "kind": "reply", "final": true,
                            "text": "Incoming update \(session.responses).\n\n" + String(repeating: "More streamed content.\n\n", count: session.responses), "ts_ms": timestamp + 4])
        }
        result["entries"] = entries
        if UITestConfig.environment["HERDR_CHAT_UX_PENDING_QUESTION"] != "1" {
            result["pending_ask"] = NSNull()
        }
        result["working"] = NSNull()
        result["model"] = ["provider": "fixture", "id": "fixture-model", "thinking_level": "high"]
        result["plan"] = plan(UITestConfig.environment["HERDR_CHAT_UX_PLAN"])
        result["recap"] = ["turn_id": "ux-reply", "text": "Fixture recap only: typography is ready for inspection."]
        return ChatMockConversation.encode(id: id, result: result)
    }

    /// The SVG in the owner's report (round 4): colours from the host page's CSS variables.
    private static let ownerSVG = """
    <svg viewBox="0 0 900 360" xmlns="http://www.w3.org/2000/svg" font-family="sans-serif" font-size="13">
      <rect x="10" y="10" width="880" height="40" rx="6" fill="none" stroke="var(--border)"/>
      <text x="26" y="35" fill="var(--fg)">▶ Play    ❚❚    1×   2×</text>
      <text x="250" y="35" fill="var(--muted)">Business · People · Systems · Data flows · Money · Rules · Pain points</text>
      <rect x="10" y="60" width="540" height="290" rx="6" fill="none" stroke="var(--border)"/>
      <text x="26" y="88" fill="var(--muted)">Consultant</text>
      <text x="26" y="106" fill="var(--fg)">How do insurers pay you: one transfer per claim, or batches?</text>
      <text x="26" y="136" fill="var(--muted)">Finance manager · Up&amp;Running</text>
      <text x="26" y="154" fill="var(--fg)">Batches. Dunebridge sends an Excel advice; Palmline only a PDF by email.</text>
      <text x="26" y="184" fill="var(--muted)">Consultant · follow-up</text>
      <text x="26" y="202" fill="var(--fg)">Does the advice carry your claim number, or theirs?</text>
      <text x="26" y="232" fill="var(--muted)">Finance manager</text>
      <text x="26" y="250" fill="var(--fg)">Ours for Dunebridge. Palmline uses its own reference… </text>
      <rect x="560" y="60" width="330" height="290" rx="6" fill="none" stroke="var(--border)"/>
      <text x="576" y="88" fill="var(--fg)" font-weight="600">What we know so far</text>
      <rect x="576" y="102" width="298" height="50" rx="4" fill="none" stroke="var(--border)"/>
      <text x="588" y="122" fill="var(--fg)">Clinic system (cloud)</text>
      <text x="588" y="140" fill="var(--muted)">Excel export · daily · owner: Ops</text>
      <rect x="576" y="160" width="298" height="50" rx="4" fill="none" stroke="var(--border)"/>
      <text x="588" y="180" fill="var(--fg)">Insurer advices</text>
      <text x="588" y="198" fill="var(--muted)">Excel (2) · PDF by email (1) · new</text>
      <rect x="576" y="218" width="298" height="50" rx="4" fill="none" stroke="var(--border)"/>
      <text x="588" y="238" fill="var(--fg)">Shared IDs</text>
      <text x="588" y="256" fill="var(--muted)">file no. ↔ claim no. ↔ advice ref</text>
      <text x="576" y="296" fill="var(--muted)">Open questions: 3</text>
      <text x="576" y="316" fill="var(--muted)">Problems expected: 4</text>
    </svg>
    """

    /// Six turns × 80 reply paragraphs: the large fixture says "example" 480 times, once
    /// per reply paragraph and nowhere else in the mock conversation (under the search cap,
    /// so `ChatUXSmokeTests` can expect the exact count).
    private static let largeTurnCount = 6
    private static let largeReplyParagraphs = 80

    /// `HERDR_CHAT_UX_LARGE=1`: a long session like the one that froze Chat search
    /// (herdrup#523 item 8). Six turns with ~14 KB replies, ~6 KB thoughts and 300-character
    /// step details, full of characters that case folding splits or expands (skin tones,
    /// flags, a ZWJ family, ß, İ, the ﬁ ligature, a decomposed é). A one-letter search
    /// finds thousands of matches.
    private static func largeTurns(endingBefore end: UInt64) -> [[String: Any]] {
        let family = "👨\u{200D}👩\u{200D}👧\u{200D}👦"
        let reply = String(repeating: "Release review: the service executes every queued request, then rechecks the cache entries 👍🏽 🇺🇸 \(family) Straße İstanbul ﬁle cafe\u{301} example.\n\n",
                           count: largeReplyParagraphs)
        let thought = String(repeating: "Considering whether the deployment needs another pass over the queue 👍🏽 \(family) STRASSE ﬁnal rese\u{301}rve.\n\n",
                             count: 40)
        let detail = String(String(repeating: "verify the release sequence step ", count: 10).prefix(300))
        var entries: [[String: Any]] = []
        var ts = end - 1_000_000
        func add(_ id: String, _ fields: [String: Any]) {
            var entry = fields
            entry["id"] = id
            entry["ts_ms"] = ts
            ts += 1_000
            entries.append(entry)
        }
        for turn in 0..<largeTurnCount {
            add("large-\(turn)u", ["kind": "user", "author": "owner", "text": "Large review \(turn): go over the release notes"])
            add("large-\(turn)t", ["kind": "thinking", "text": thought])
            for step in 0..<(turn == 0 ? 50 : 4) {
                add("large-\(turn)s\(step)", ["kind": "step", "tool": "bash", "intent": "Verifying release step \(step)",
                                              "status": "ok", "detail": detail])
            }
            add("large-\(turn)r", ["kind": "reply", "final": true, "text": reply])
            add("large-\(turn)e", ["kind": "turn_end", "status": "done"])
        }
        return entries
    }

    /// `HERDR_CHAT_UX_LONG_SESSION=1`: a page shaped like the long autonomous session whose
    /// chat lagged in build 221 (`first-page-p9Z.json`: 1709 entries in 20 turns, 922 steps,
    /// 364 thoughts, 252 replies, 109 notes). Twenty turns of thirteen rounds, each a thought
    /// or two, three or four steps and a reply, a note every few rounds, a plan and an
    /// answered question in some turns: about 1,670 entries and 650 chat rows, with the
    /// payload's text lengths (replies ~280 characters with inline markdown, thoughts ~430,
    /// step details ~210, notes ~320).
    private static func longSessionTurns(endingBefore end: UInt64) -> [[String: Any]] {
        let reply = "Checked the **release queue**: `herdr-app` is green on main, and the worker picked up the next job. "
            + "Nothing else is pending, so I will *watch the run* and report when it finishes; the tail of the log "
            + "is quiet and the cache entries are fresh."
        let thought = String(repeating: "The run is still going, so the next step is to read its newest log lines and compare them with the last good build before deciding anything. ", count: 3)
        let detail = "gh run view 40167206376 -R jerryfane/herdrup --log-failed | grep -n 'error' | head -40 && echo checked the native build diagnostics for the simulator job"
        let noteBody = String(repeating: "Message from the fleet: the review of the change is in, read it with gitmoot message show. ", count: 3)
        var entries: [[String: Any]] = []
        var ts = end - 4_000_000
        func add(_ id: String, _ fields: [String: Any]) {
            var entry = fields
            entry["id"] = id
            entry["ts_ms"] = ts
            ts += 1_000
            entries.append(entry)
        }
        for turn in 0..<20 {
            add("long-\(turn)u", ["kind": "user", "author": "owner",
                                  "text": "Long session \(turn): keep the release moving and report back."])
            for round in 0..<13 {
                let id = "long-\(turn)-\(round)"
                for t in 0..<(round % 3 == 0 ? 2 : 1) {
                    add("\(id)t\(t)", ["kind": "thinking", "text": thought])
                }
                for step in 0..<(round % 2 == 0 ? 4 : 3) {
                    add("\(id)s\(step)", ["kind": "step", "tool": "bash", "status": "ok",
                                          "intent": "Reading native build failure diagnostics", "detail": detail])
                }
                add("\(id)r", ["kind": "reply", "final": round == 12, "text": "Round \(round) of turn \(turn). " + reply])
                if round % 5 < 2 {
                    add("\(id)n", ["kind": "note", "source": "gitmoot", "from": "herdr-kimi-review",
                                   "title": "gitmoot reply event for job org-reply:herdr-app \(turn).\(round): new inbox activity",
                                   "body": noteBody])
                }
            }
            if turn % 4 == 0 {
                add("long-\(turn)p", ["kind": "plan", "items": [["text": "Ship the release", "done": false]]])
            }
            if turn % 4 == 1 {
                add("long-\(turn)a", ["kind": "ask", "questions": [[
                    "question": "Merge the release branch?", "options": ["Yes", "Not yet"], "multi": false, "recommended": 0,
                ]], "answer": ["Yes"]])
            }
            add("long-\(turn)e", ["kind": "turn_end", "status": "done"])
        }
        return entries
    }

    /// The to-do fixture: by default two open items; `six` puts the in-progress item in the
    /// middle of six; `done` finishes every item.
    private static func plan(_ variant: String?) -> [[String: Any]] {
        switch variant {
        case "six":
            return [
                ["text": "Plan item one", "done": true, "status": "completed", "phase": "Build"],
                ["text": "Plan item two", "done": true, "status": "completed", "phase": "Build"],
                ["text": "Plan item three", "done": false, "status": "in_progress", "phase": "Build"],
                ["text": "Plan item four", "done": false, "status": "pending", "phase": "Build"],
                ["text": "Plan item five", "done": false, "status": "pending", "phase": "Ship"],
                ["text": "Plan item six", "done": false, "status": "pending", "phase": "Ship"]
            ]
        case "done":
            return [
                ["text": "Plan item one", "done": true, "status": "completed"],
                ["text": "Plan item two", "done": true, "status": "completed"],
                ["text": "Plan item three", "done": true, "status": "completed"]
            ]
        default:
            return [
                ["text": "Review the table", "done": false, "status": "in_progress", "phase": "Verification"],
                ["text": "Ship after review", "done": false, "status": "blocked", "phase": "Verification", "blocker": "Independent review"]
            ]
        }
    }

    private static let toolsGramFiles: [String: (name: String, mime: String, data: Data)] = [
        releaseGramID: (document, "text/markdown", releaseNotesData),
        "ux-gram-html": (htmlDocument, "text/html", htmlPreviewData),
        "ux-gram-audio": ("Audio/Sample.mp3", "audio/mpeg", smokeMP3Data),
        "ux-gram-chart": ("Metrics/Latency.png", "image/png", smokePNGData),
        "ux-gram-webm": (webmName, "video/webm", webmData),
        "ux-gram-other-agent": ("OtherAgent.md", "text/markdown", Data("Other agent file".utf8)),
        "ux-gram-other-host": ("RemoteHost.md", "text/markdown", Data("Remote host file".utf8)),
    ]

    private static let webmName = "Videos/Demo.webm"
    /// A WebM file's header (EBML with doc type "webm"), which no iPhone can play.
    private static let webmData = Data([0x1A, 0x45, 0xDF, 0xA3, 0x87, 0x42, 0x82, 0x84]) + Data("webm".utf8)

    private static func gramToolsReply(method: String?, id: String, params: [String: Any]) async -> String? {
        let includeLargeMedia = UITestConfig.environment["HERDR_CHAT_UX_LARGE_MEDIA"] == "1"
        switch method {
        case "pane.send_text":
            let paneID = params["pane_id"] as? String ?? ""
            let text = params["text"] as? String ?? ""
            let hex = text.utf8.map { String(format: "%02x", $0) }.joined()
            recordTerminalSend("pane.send_text:\(paneID):\(hex)")
            return ChatMockConversation.encode(id: id, result: [:])
        case "agent.send_keys":
            let target = params["target"] as? String ?? ""
            let keys = (params["keys"] as? [String] ?? []).joined(separator: ",")
            recordTerminalSend("agent.send_keys:\(target):\(keys)")
            return ChatMockConversation.encode(id: id, result: [:])
        case "pane.send_keys":
            let paneID = params["pane_id"] as? String ?? ""
            let keys = (params["keys"] as? [String] ?? []).joined(separator: ",")
            recordTerminalSend("pane.send_keys:\(paneID):\(keys)")
            return ChatMockConversation.encode(id: id, result: [:])
        case "agent.prompt":
            let target = params["target"] as? String ?? ""
            recordTerminalSend("agent.prompt:\(target)")
            return nil
        case "pane.list":
            var panes: [[String: Any]] = [
                [
                    "pane_id": ChatMockTransport.paneID,
                    "terminal_id": "t-herdr-app",
                    "workspace_id": "w9",
                    "tab_id": "tab-1",
                    "agent": "omp",
                ]
            ]
            for shell in session.shellPanes {
                var item: [String: Any] = [
                    "pane_id": shell.paneID,
                    "terminal_id": "t-\(shell.paneID)",
                    "workspace_id": "w9",
                    "tab_id": "tab-1",
                ]
                if let label = shell.label {
                    item["label"] = label
                }
                if let cwd = shell.cwd {
                    item["cwd"] = cwd
                }
                panes.append(item)
            }
            return ChatMockConversation.encode(id: id, result: ["type": "pane_list", "panes": panes])
        case "pane.split":
            session.nextShell += 1
            let paneID = "w9:p\(session.nextShell)"
            let cwd = params["cwd"] as? String
            session.shellPanes.append((paneID: paneID, label: nil, cwd: cwd))
            return ChatMockConversation.encode(id: id, result: ["pane": ["pane_id": paneID]])
        case "pane.rename":
            let paneID = params["pane_id"] as? String ?? ""
            let label = params["label"] as? String ?? ""
            if let idx = session.shellPanes.firstIndex(where: { $0.paneID == paneID }) {
                session.shellPanes[idx].label = label
            }
            return ChatMockConversation.encode(id: id, result: ["pane": ["pane_id": paneID, "label": label]])
        case "pane.close":
            let paneID = params["pane_id"] as? String ?? ""
            session.shellPanes.removeAll { $0.paneID == paneID }
            return ChatMockConversation.encode(id: id, result: [:])
        case "gram.list":
            let beforeID = params["before_id"] as? String
            var messages: [[String: Any]]
            if beforeID != nil {
                messages = []
            } else {
                messages = [
                    [
                        "id": releaseGramID,
                        "direction": "agent_to_owner",
                        "from": "herdr-app",
                        "text": "Release notes for conversation tools.",
                        "created_unix_ms": timestamp,
                        "read_by_owner": false,
                        "file": [
                            "name": document,
                            "size": releaseNotesData.count,
                            "mime": "text/markdown",
                            "sha256": "ux-release-sha256",
                        ],
                    ],
                    [
                        "id": "ux-gram-html",
                        "direction": "agent_to_owner",
                        "from": "herdr-app",
                        "text": "Interactive HTML preview",
                        "created_unix_ms": timestamp - 15_000,
                        "read_by_owner": true,
                        "file": [
                            "name": htmlDocument,
                            "size": htmlPreviewData.count,
                            "mime": "text/html",
                            "sha256": "ux-html-sha256",
                        ],
                    ],
                    [
                        "id": "ux-gram-audio",
                        "direction": "agent_to_owner",
                        "from": "herdr-app",
                        "text": "Sample audio clip",
                        "created_unix_ms": timestamp - 30_000,
                        "read_by_owner": true,
                        "file": [
                            "name": "Audio/Sample.mp3",
                            "size": smokeMP3Data.count,
                            "mime": "audio/mpeg",
                            "sha256": "ux-audio-sha256",
                        ],
                    ],
                    [
                        "id": "ux-gram-chart",
                        "direction": "agent_to_owner",
                        "from": "herdr-app",
                        "text": "Latency comparison",
                        "created_unix_ms": timestamp - 60_000,
                        "read_by_owner": true,
                        "file": [
                            "name": "Metrics/Latency.png",
                            "size": smokePNGData.count,
                            "mime": "image/png",
                            "sha256": "ux-chart-sha256",
                        ],
                    ],
                    [
                        "id": "ux-gram-other-agent",
                        "direction": "agent_to_owner",
                        "from": "keephair",
                        "text": "Other agent decoy",
                        "created_unix_ms": timestamp - 120_000,
                        "read_by_owner": true,
                        "file": [
                            "name": "OtherAgent.md",
                            "size": 16,
                            "mime": "text/markdown",
                            "sha256": "ux-other-agent-sha256",
                        ],
                    ],
                    [
                        "id": "ux-gram-other-host",
                        "direction": "agent_to_owner",
                        "from": "remote-1/herdr-app",
                        "machine_label": "remote-box",
                        "text": "Other host decoy",
                        "created_unix_ms": timestamp - 180_000,
                        "read_by_owner": true,
                        "file": [
                            "name": "RemoteHost.md",
                            "size": 16,
                            "mime": "text/markdown",
                            "sha256": "ux-other-host-sha256",
                        ],
                    ],
                ]
                if includeLargeMedia {
                    messages.insert([
                        "id": largeVideoGramID,
                        "direction": "agent_to_owner",
                        "from": "herdr-app",
                        "text": "Large demo video",
                        "created_unix_ms": timestamp + 1_000,
                        "read_by_owner": true,
                        "file": [
                            "name": largeVideoName,
                            "size": largeVideoSize,
                            "mime": "video/mp4",
                            "sha256": "ux-large-video-sha256",
                        ],
                    ], at: 0)
                }
                if UITestConfig.environment["HERDR_CHAT_UX_WEBM"] == "1" {
                    messages.insert([
                        "id": "ux-gram-webm",
                        "direction": "agent_to_owner",
                        "from": "herdr-app",
                        "text": "Demo video as WebM",
                        "created_unix_ms": timestamp + 1_000,
                        "read_by_owner": true,
                        "file": [
                            "name": webmName,
                            "size": webmData.count,
                            "mime": "video/webm",
                            "sha256": "ux-webm-sha256",
                        ],
                    ], at: 0)
                }
            }
            return ChatMockConversation.encode(id: id, result: [
                "type": "gram_list",
                "messages": messages,
                "digest": "ux-tools-digest-1",
                "store_id": "ux-tools-store",
                "has_more": false,
                "unread_count": 1,
            ])

        case "gram.get_file":
            if ChatMockAttachments.handles(params["id"] as? String) { return nil }
            guard let messageID = params["id"] as? String,
                  let entry = toolsGramFiles[messageID] else {
                return ChatMockConversation.error(id: id, code: "not_found", message: "Attachment not found")
            }
            return ChatMockConversation.encode(id: id, result: [
                "type": "gram_file_content",
                "name": entry.name,
                "mime": entry.mime,
                "size": entry.data.count,
                "data_base64": entry.data.base64EncodedString(),
            ])

        case "gram.get_file_chunk":
            if ChatMockAttachments.handles(params["id"] as? String) { return nil }
            guard let messageID = params["id"] as? String else {
                return ChatMockConversation.error(id: id, code: "not_found", message: "Attachment not found")
            }
            let offset = (params["offset"] as? Int) ?? (params["offset"] as? NSNumber)?.intValue ?? 0
            if includeLargeMedia && messageID == largeVideoGramID {
                try? await Task.sleep(for: .milliseconds(20))
                let clampedOffset = min(max(offset, 0), largeVideoSize)
                let chunkEnd = min(clampedOffset + HerdrClient.gramMaxChunkBytes, largeVideoSize)
                let slice = largeVideoChunk(offset: clampedOffset, length: chunkEnd - clampedOffset)
                return ChatMockConversation.encode(id: id, result: [
                    "type": "gram_file_chunk",
                    "name": largeVideoName,
                    "mime": "video/mp4",
                    "size": largeVideoSize,
                    "offset": clampedOffset,
                    "data_base64": slice.base64EncodedString(),
                ])
            }
            guard let entry = toolsGramFiles[messageID] else {
                return ChatMockConversation.error(id: id, code: "not_found", message: "Attachment not found")
            }
            let clampedOffset = min(max(offset, 0), entry.data.count)
            let chunkEnd = min(clampedOffset + HerdrClient.gramMaxChunkBytes, entry.data.count)
            let slice = entry.data.subdata(in: clampedOffset..<chunkEnd)
            return ChatMockConversation.encode(id: id, result: [
                "type": "gram_file_chunk",
                "name": entry.name,
                "mime": entry.mime,
                "size": entry.data.count,
                "offset": clampedOffset,
                "data_base64": slice.base64EncodedString(),
            ])

        default:
            return nil
        }
    }
}
#endif
