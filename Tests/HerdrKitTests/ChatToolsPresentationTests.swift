import Foundation
import XCTest
@testable import HerdrKit

final class ChatToolsPresentationTests: XCTestCase {
    func testClassifyPreviewKinds() {
        XCTAssertEqual(ChatPreviewKind.classify(path: "fireflies.html"), .html)
        XCTAssertEqual(ChatPreviewKind.classify(path: "pages/INDEX.HTM"), .html)
        XCTAssertEqual(ChatPreviewKind.classify(path: "Reports/Release.md"), .markdown)
        XCTAssertEqual(ChatPreviewKind.classify(path: "docs/guide.mdx"), .markdown)
        XCTAssertEqual(ChatPreviewKind.classify(path: "Metrics/Latency.png"), .image)
        XCTAssertEqual(ChatPreviewKind.classify(path: "photo.WEBP"), .image)
        XCTAssertEqual(ChatPreviewKind.classify(path: "App/ChatTools.swift"), .source)
        XCTAssertEqual(ChatPreviewKind.classify(path: "Makefile"), .source)
    }

    func testBrowserControlsOnlyForHTMLAndNoViewportToggleOnIPhone() {
        XCTAssertTrue(ChatPreviewKind.html.showsBrowserBar)
        XCTAssertFalse(ChatPreviewKind.markdown.showsBrowserBar)
        XCTAssertFalse(ChatPreviewKind.source.showsBrowserBar)
        XCTAssertFalse(ChatPreviewKind.image.showsBrowserBar)

        // iPhone never gets the viewport toggle even if the panel width exceeds 352pt (e.g. 393pt iPhone 15).
        XCTAssertFalse(ChatPreviewKind.html.showsViewportToggle(isPhone: true, canNarrow: true))
        XCTAssertFalse(ChatPreviewKind.html.showsViewportToggle(isPhone: true, canNarrow: false))

        // Wide devices (iPad) get the viewport toggle for HTML when wide enough to narrow.
        XCTAssertTrue(ChatPreviewKind.html.showsViewportToggle(isPhone: false, canNarrow: true))
        XCTAssertFalse(ChatPreviewKind.html.showsViewportToggle(isPhone: false, canNarrow: false))

        // Non-HTML never gets the viewport toggle.
        XCTAssertFalse(ChatPreviewKind.markdown.showsViewportToggle(isPhone: false, canNarrow: true))
        XCTAssertFalse(ChatPreviewKind.source.showsViewportToggle(isPhone: false, canNarrow: true))
        XCTAssertFalse(ChatPreviewKind.image.showsViewportToggle(isPhone: false, canNarrow: true))
    }

    func testFooterMetadataStrings() {
        XCTAssertEqual(ChatPreviewFooter.htmlStatus(isPhone: true, isPhoneViewport: false, isRaw: false), "HTML · Live preview")
        XCTAssertEqual(ChatPreviewFooter.htmlStatus(isPhone: false, isPhoneViewport: true, isRaw: false), "HTML · Phone (375pt)")
        XCTAssertEqual(ChatPreviewFooter.htmlStatus(isPhone: false, isPhoneViewport: false, isRaw: false), "HTML · Full width")
        XCTAssertEqual(ChatPreviewFooter.htmlStatus(isPhone: false, isPhoneViewport: false, isRaw: true), "HTML · Source")

        XCTAssertEqual(ChatPreviewFooter.markdownStatus(text: "# Hello\n\nOne two three"), "Markdown · 5 words")
        XCTAssertEqual(ChatPreviewFooter.markdownStatus(text: "Hello"), "Markdown · 1 word")

        XCTAssertEqual(ChatPreviewFooter.sourceStatus(path: "App/ChatTools.swift", text: "a\nb\nc"), "Swift · 3 lines")
        XCTAssertEqual(ChatPreviewFooter.sourceStatus(path: "Makefile", text: "all:"), "Text · 1 line")

        XCTAssertEqual(ChatPreviewFooter.imageStatus(path: "ref-card.png", pixelWidth: 1040, pixelHeight: 880, byteCount: 103_424),
                       "PNG · 1040×880 · 101 KB")
    }

    func testPromptDayGroupsAndCompactAges() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 12, minute: 0))!
        let twoMinAgo = now.addingTimeInterval(-120)
        let yesterday = cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 10, minute: 0))!
        let lastWeek = cal.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 10, minute: 0))!
        let lastYear = cal.date(from: DateComponents(year: 2025, month: 11, day: 5, hour: 10, minute: 0))!

        XCTAssertEqual(ChatPromptFormatting.dayGroupTitle(for: twoMinAgo, now: now, calendar: cal), "Today")
        XCTAssertEqual(ChatPromptFormatting.dayGroupTitle(for: yesterday, now: now, calendar: cal), "Yesterday")
        XCTAssertEqual(ChatPromptFormatting.dayGroupTitle(for: lastWeek, now: now, calendar: cal), "Dec 10")
        XCTAssertEqual(ChatPromptFormatting.dayGroupTitle(for: lastYear, now: now, calendar: cal), "Nov 5, 2025")

        XCTAssertEqual(ChatPromptFormatting.compactAge(for: now.addingTimeInterval(-10), now: now), "now")
        XCTAssertEqual(ChatPromptFormatting.compactAge(for: twoMinAgo, now: now), "2m")
        XCTAssertEqual(ChatPromptFormatting.compactAge(for: now.addingTimeInterval(-7200), now: now), "2h")
        XCTAssertEqual(ChatPromptFormatting.compactAge(for: yesterday, now: now), "1d")
    }
}
