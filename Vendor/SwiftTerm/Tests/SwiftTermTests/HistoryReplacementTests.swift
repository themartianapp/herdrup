//
//  HistoryReplacementTests.swift
//  SwiftTermTests
//
//  herdr (#726): the embedder replaces a live terminal's history -- after an unpark from
//  a backfill read, after a reconnect from a keyframe -- by feeding it through the same
//  emulator, which kept whatever modes the pane had set. A retained scroll region made
//  the history scroll inside the region instead of into the scrollback: a 300-row
//  backfill kept 24 rows. Fed after `Terminal.historyReplacementSequence`, the history
//  must land exactly as it does on a fresh terminal, whatever the live one kept.
//
//  The steps mirror the app (`LiveTerminalView.Coordinator`): parking frees the
//  scrollback (`changeHistorySize(0)`), unparking gives the ring back, and the reset
//  that follows feeds the history, an SGR reset, then the visible clear and the seed.
//

import Testing
@testable import SwiftTerm

private let cols = 80
private let rows = 24
private let ring = 4000

/// The app's visible clear before a seed (`clearSequence`).
private let clearSequence = "\u{1b}[2J\u{1b}[H"
/// A one-screen keyframe seed, rows separated by CR LF like the server's.
private let seed = (0..<rows).map { "seed \($0)" }.joined (separator: "\r\n")

private func backfill (_ call: Int, _ count: Int = 300) -> String {
    (0..<count).map { "BACKFILL-\(call) row \($0)" }.joined (separator: "\r\n")
}

private func makeTerminal () -> Terminal {
    let (terminal, _) = TerminalTestHarness.makeTerminal (cols: cols, rows: rows, scrollback: ring)
    terminal.preservesScrollbackLayout = true
    return terminal
}

/// Every row of the normal buffer, oldest first.
private func normalText (_ terminal: Terminal) -> [String] {
    (0..<terminal.normalBuffer.lines.count).map {
        terminal.normalBuffer.translateBufferLineToString (lineIndex: $0, trimRight: true)
    }
}

/// A reset on a server whose keyframes carry no history: the backfill read lands above
/// the seed (the app's legacy-backfill branch).
private func resetWithBackfill (_ terminal: Terminal, _ history: String) {
    terminal.feed (byteArray: Terminal.historyReplacementSequence)
    terminal.feed (text: history)
    terminal.feed (text: "\u{1b}[0m")
    terminal.feed (text: clearSequence)
    terminal.feed (text: seed)
}

/// A reset whose keyframe carries history (the app's `seedKeyframeHistory`): after the
/// history, `rows` line feeds scroll exactly the history rows off the top.
private func resetWithKeyframeHistory (_ terminal: Terminal, _ history: String) {
    terminal.feed (byteArray: Terminal.historyReplacementSequence)
    terminal.feed (text: history)
    terminal.feed (text: "\u{1b}[0m" + String (repeating: "\r\n", count: rows))
    terminal.feed (text: clearSequence)
    terminal.feed (text: seed)
}

/// Modes a live pane may have left set when its history is replaced.
private let retainedModes: [(String, String)] = [
    ("a scroll region", "\u{1b}[2;20r"),
    ("a scroll region and origin mode", "\u{1b}[2;20r\u{1b}[?6h"),
    ("left/right margins", "\u{1b}[?69h\u{1b}[10;40s"),
    ("insert mode", "\u{1b}[4h"),
    ("no autowrap", "\u{1b}[?7l"),
    ("DEC line drawing", "\u{1b}(0"),
    ("the alternate screen", "\u{1b}[?1049h"),
    ("synchronized output mode (DEC 2026)", "\u{1b}[?2026h"),
]

/// A polled `pane.read`: every recent row, the newest last.
private func snapshot (_ lines: [String]) -> ArraySlice<UInt8> {
    ArraySlice (lines.joined (separator: "\r\n").utf8)
}

private func numbered (_ range: ClosedRange<Int>) -> [String] {
    range.map { "line \($0)" }
}

private func scrollUp (_ terminal: Terminal, to row: Int) {
    terminal.userScrolling = true
    terminal.normalBuffer.yDisp = row
}

/// herdrup #1612: an ordinary server's pane is read again and again, each read holding
/// up to 1,000 rows that overlap the one before.
@Suite("herdr polled snapshots")
struct PolledSnapshotTests {

    @Test("the same snapshot twice holds every row once")
    func sameSnapshotTwice () {
        let terminal = makeTerminal ()
        terminal.replaceContents (snapshot (numbered (1...60)))
        terminal.replaceContents (snapshot (numbered (1...60)))
        #expect (normalText (terminal) == numbered (1...60))
    }

    @Test("new rows are added once, and a line printed twice on purpose stays twice")
    func repeatedLineIsKept () {
        let terminal = makeTerminal ()
        let first = numbered (1...40) + ["same", "same"]
        terminal.replaceContents (snapshot (first))
        terminal.replaceContents (snapshot (first + ["same", "end"]))
        #expect (normalText (terminal) == first + ["same", "end"])
    }

    @Test("at the 1,000-row limit the oldest row goes and the marker stays once")
    func limitWithMarker () {
        let terminal = makeTerminal ()
        var all = numbered (1...1100)
        all [500] = "MARKER"
        for end in [1000, 1001, 1100] {
            terminal.replaceContents (snapshot (Array (all [(end - 1000)..<end])))
        }
        #expect (normalText (terminal) == Array (all [100..<1100]))
        #expect (normalText (terminal).filter { $0 == "MARKER" }.count == 1)
    }

    @Test("a reader keeps the rows being read, below and at the limit")
    func readerStays () {
        let terminal = makeTerminal ()
        terminal.replaceContents (snapshot (numbered (1...1000)))
        scrollUp (terminal, to: 300)
        terminal.replaceContents (snapshot (numbered (31...1030)))
        #expect (terminal.normalBuffer.yDisp == 270)
        #expect (normalText (terminal) [terminal.normalBuffer.yDisp] == "line 301")

        let short = makeTerminal ()
        short.replaceContents (snapshot (numbered (1...200)))
        scrollUp (short, to: 50)
        short.replaceContents (snapshot (numbered (1...230)))
        #expect (short.normalBuffer.yDisp == 50)
    }

    @Test("a reader stays when rows below the first one were redrawn")
    func readerStaysWhenTheScreenBelowChanges () {
        let terminal = makeTerminal ()
        terminal.replaceContents (snapshot (numbered (1...100)))
        scrollUp (terminal, to: 70)
        var next = numbered (6...105)
        next [70] = "redrawn"
        terminal.replaceContents (snapshot (next))
        #expect (normalText (terminal) [terminal.normalBuffer.yDisp] == "line 71")
    }

    @Test("a reader whose rows are gone gets a valid row, and the tail is still followed")
    func readerRowsGone () {
        let terminal = makeTerminal ()
        terminal.replaceContents (snapshot (numbered (1...200)))
        scrollUp (terminal, to: 150)
        terminal.replaceContents (snapshot (["cleared"]))
        #expect (terminal.normalBuffer.yDisp == 0)

        let tail = makeTerminal ()
        tail.replaceContents (snapshot (numbered (1...200)))
        tail.replaceContents (snapshot (numbered (1...300)))
        #expect (tail.normalBuffer.yDisp == tail.normalBuffer.yBase)
        #expect (normalText (tail).last == "line 300")
    }

    @Test("a selection learns how far its rows moved without a reader")
    func selectionShift () {
        let terminal = makeTerminal ()
        terminal.replaceContents (snapshot (numbered (1...100)))
        #expect (terminal.replaceContents (snapshot (numbered (4...103)), tracking: true) == 3)
        #expect (terminal.replaceContents (snapshot (["cleared"]), tracking: true) == nil)
    }
}

@Suite("herdr history replacement")
struct HistoryReplacementTests {

    @Test("unparking re-seeds the backfill as a fresh attach does, whatever modes were kept",
          arguments: retainedModes.indices)
    func unparkBackfillMatchesFreshAttach (mode: Int) {
        let (name, modes) = retainedModes [mode]

        let fresh = makeTerminal ()
        resetWithBackfill (fresh, backfill (2))

        // A live pane: attached, its own modes set, output since; then parked and shown.
        let live = makeTerminal ()
        resetWithBackfill (live, backfill (1))
        live.feed (text: "\r\n" + modes)
        for i in 0..<50 { live.feed (text: "live \(i)\r\n") }
        live.changeHistorySize (0)        // park
        live.changeHistorySize (ring)     // unpark
        resetWithBackfill (live, backfill (2))

        let text = normalText (live)
        #expect (text.contains ("BACKFILL-2 row 0"), "\(name): the oldest backfill row reached the scrollback")
        #expect (!text.contains { $0.hasPrefix ("BACKFILL-1") || $0.hasPrefix ("live ") },
                 "\(name): nothing from before the park is left")
        #expect (text == normalText (fresh), "\(name): the buffer is the one a fresh attach builds")
        #expect (!live.isCurrentBufferAlternate, "\(name): history belongs to the main screen")
    }

    @Test("a reconnect's keyframe history lands as on a fresh terminal, whatever modes were kept",
          arguments: retainedModes.indices)
    func keyframeHistoryMatchesFreshTerminal (mode: Int) {
        let (name, modes) = retainedModes [mode]

        let fresh = makeTerminal ()
        resetWithKeyframeHistory (fresh, backfill (2))

        let live = makeTerminal ()
        resetWithKeyframeHistory (live, backfill (1))
        live.feed (text: "\r\n" + modes)
        for i in 0..<50 { live.feed (text: "live \(i)\r\n") }
        resetWithKeyframeHistory (live, backfill (2))

        let text = normalText (live)
        #expect (text.contains ("BACKFILL-2 row 0"), "\(name): the oldest history row reached the scrollback")
        #expect (text == normalText (fresh), "\(name): the buffer is the one a fresh terminal builds")
    }

    @Test("the issue's probe: a 300-row backfill under a retained scroll region keeps its 276 scrollback rows")
    func issueProbe () {
        let live = makeTerminal ()
        resetWithBackfill (live, backfill (1))
        live.feed (text: "\u{1b}[2;20r")
        live.changeHistorySize (0)
        live.changeHistorySize (ring)
        resetWithBackfill (live, backfill (2))

        let kept = normalText (live).filter { $0.hasPrefix ("BACKFILL-2 row ") }.count
        // The last screen of the backfill is erased by the visible clear and repainted by the
        // seed, exactly as on a fresh attach: 300 - 24 rows stay above it.
        #expect (kept == 300 - rows)
    }

    @Test
    func historyReplacementClearsSynchronizedOutput () {
        let live = makeTerminal ()
        live.feed (text: "\u{1b}[?2026h")
        #expect (live.synchronizedOutputActive)
        live.feed (byteArray: Terminal.historyReplacementSequence)
        #expect (!live.synchronizedOutputActive)
    }
}
