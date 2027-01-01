import Foundation
import XCTest
@testable import HerdrKit

final class GuestMessagesTests: XCTestCase {
    private func decodeEntry(_ json: String) throws -> TranscriptEntry {
        try JSONDecoder().decode(TranscriptEntry.self, from: Data(json.utf8))
    }

    // MARK: - Both wire forms & legacy label parsing

    func testWireGuestViaHerdrUpAndMcpAndUnknownVia() throws {
        let herdrup = try decodeEntry(#"""
            {"id":"u1","ts_ms":1000,"kind":"user","text":"Check the build","author":"guest","author_name":"Maya"}
            """#)
        XCTAssertEqual(herdrup.kind, .user(text: "Check the build", author: .guest(name: "Maya", via: .herdrup)))

        let mcp = try decodeEntry(#"""
            {"id":"u2","ts_ms":2000,"kind":"user","text":"Run the bench","author":"guest","author_name":"Noor","author_via":"mcp"}
            """#)
        XCTAssertEqual(mcp.kind, .user(text: "Run the bench", author: .guest(name: "Noor", via: .mcp)))

        let unknownVia = try decodeEntry(#"""
            {"id":"u3","ts_ms":3000,"kind":"user","text":"Ping","author":"guest","author_name":"Maya","author_via":"carrier_pigeon"}
            """#)
        XCTAssertEqual(unknownVia.kind, .user(text: "Ping", author: .guest(name: "Maya", via: .herdrup)))

        let nonStringVia = try decodeEntry(#"""
            {"id":"u4","ts_ms":4000,"kind":"user","text":"Ping","author":"guest","author_name":"Maya","author_via":42}
            """#)
        XCTAssertEqual(nonStringVia.kind, .user(text: "Ping", author: .guest(name: "Maya", via: .herdrup)))
    }

    func testLegacyServerLabelStrippedAndPromotedToMcpGuest() throws {
        let entry = try decodeEntry(#"""
            {"id":"u5","ts_ms":5000,"kind":"user","text":"Taro-Orca (via MCP): Check mobile layout","author":"owner"}
            """#)
        XCTAssertEqual(entry.kind, .user(text: "Check mobile layout", author: .guest(name: "Taro-Orca", via: .mcp)))

        // Absent author behaves like owner on older servers.
        let omittedAuthor = try decodeEntry(#"""
            {"id":"u6","ts_ms":6000,"kind":"user","text":"  Taro  (via MCP): Second line\nkept intact"}
            """#)
        XCTAssertEqual(omittedAuthor.kind, .user(text: "Second line\nkept intact", author: .guest(name: "Taro", via: .mcp)))

        // First marker wins.
        let doubleMarker = try decodeEntry(#"""
            {"id":"u7","ts_ms":7000,"kind":"user","text":"Taro (via MCP): Lena (via MCP): hello","author":"owner"}
            """#)
        XCTAssertEqual(doubleMarker.kind, .user(text: "Lena (via MCP): hello", author: .guest(name: "Taro", via: .mcp)))
    }

    func testLegacyLabelBoundaryAndNewlineRejection() throws {
        // Marker after a line break stays ordinary owner text.
        let afterNewline = try decodeEntry(#"""
            {"id":"u8","ts_ms":8000,"kind":"user","text":"First line\nTaro (via MCP): not a label","author":"owner"}
            """#)
        XCTAssertEqual(afterNewline.kind, .user(text: "First line\nTaro (via MCP): not a label", author: .owner))

        let afterCR = GuestPromptAttribution.normalize(
            rawAuthor: "owner", authorName: nil, authorVia: nil,
            text: "Intro\rTaro (via MCP): body"
        )
        XCTAssertEqual(afterCR.author, .owner)
        XCTAssertEqual(afterCR.text, "Intro\rTaro (via MCP): body")

        // Exactly 64 characters matches; 65 does not.
        let label64 = String(repeating: "a", count: 64)
        let ok64 = GuestPromptAttribution.normalize(
            rawAuthor: "owner", authorName: nil, authorVia: nil,
            text: "\(label64) (via MCP): ok"
        )
        XCTAssertEqual(ok64.author, .guest(name: label64, via: .mcp))
        XCTAssertEqual(ok64.text, "ok")

        let label65 = String(repeating: "a", count: 65)
        let tooLong = GuestPromptAttribution.normalize(
            rawAuthor: "owner", authorName: nil, authorVia: nil,
            text: "\(label65) (via MCP): too long"
        )
        XCTAssertEqual(tooLong.author, .owner)
        XCTAssertEqual(tooLong.text, "\(label65) (via MCP): too long")

        // Empty or whitespace-only label stays ordinary text.
        let emptyLabel = GuestPromptAttribution.normalize(
            rawAuthor: "owner", authorName: nil, authorVia: nil,
            text: " (via MCP): no label"
        )
        XCTAssertEqual(emptyLabel.author, .owner)

        let blankLabel = GuestPromptAttribution.normalize(
            rawAuthor: "owner", authorName: nil, authorVia: nil,
            text: "    (via MCP): blank label"
        )
        XCTAssertEqual(blankLabel.author, .owner)
    }

    func testDownstreamConsumersSeeNormalizedGuestAndStrippedText() throws {
        let entries: [TranscriptEntry] = [
            try decodeEntry(#"{"id":"u1","ts_ms":1000,"kind":"user","text":"Owner question","author":"owner"}"#),
            try decodeEntry(#"{"id":"u2","ts_ms":2000,"kind":"user","text":"Noor (via MCP): Check Android too","author":"owner"}"#),
            try decodeEntry(#"{"id":"u3","ts_ms":3000,"kind":"user","text":"Second owner question","author":"owner"}"#),
        ]
        let turns = TranscriptGrouping.turns(entries)
        XCTAssertEqual(turns[1].promptAuthor, .guest(name: "Noor", via: .mcp))
        XCTAssertEqual(turns[1].promptText, "Check Android too")

        // Up-arrow ("previous mine") skips the legacy MCP guest turn.
        XCTAssertEqual(
            TranscriptPreviousMine.step(in: turns, above: "u3", hasOlder: false, honoursOrigin: false),
            .jump(turnID: "u1")
        )

        // Prompt history sees the stripped text and guest author.
        let history = AgentPromptHistoryItem.extract(from: turns, honoursOrigin: false)
        let mcpItem = history.first { $0.turnID == "u2" }
        XCTAssertEqual(mcpItem?.excerpt, "Check Android too")
        XCTAssertEqual(mcpItem?.author, .guest(name: "Noor", via: .mcp))
    }

    // MARK: - Owner vs guest reader & app name lookup (known, unknown, ambiguous)

    func testAppNameLookupKnownUnknownAndAmbiguous() {
        func connection(_ cid: String, _ label: String, _ client: String, endedMs: Int64? = nil) -> McpConnection {
            McpConnection(cid: cid, label: label, clientName: client, machines: [], createdMs: 1, lastUsedMs: 0,
                          endedMs: endedMs)
        }
        let map = GuestPromptPresentation.clientNamesByLabel(from: [
            connection("1", "Noor", "Orca"),
            connection("2", "Noor", "Orca"), // still one distinct app
            connection("3", "Noor", ""), // a link nobody opened
            connection("4", "Kira", "Orca"),
            connection("5", "Kira", "Claude"), // two apps under one name
            connection("6", "Milo", ""),
            connection("7", "Ines", "Orca", endedMs: 2), // its messages stay in the chat
        ])
        XCTAssertEqual(map["Ines"], "Orca")
        XCTAssertEqual(map["Noor"], "Orca")
        XCTAssertNil(map["Kira"])
        XCTAssertNil(map["Milo"])
        XCTAssertNil(map["noor"]) // exact match only
    }

    func testOwnerReaderHeadersAndAccessibility() {
        let apps = ["Noor": "Orca"]

        // Owner's own message stays on the right (nil header).
        XCTAssertNil(GuestPromptPresentation.header(for: .owner, reader: .owner, mcpClientNames: apps))
        XCTAssertNil(GuestPromptPresentation.header(for: nil, reader: .owner, mcpClientNames: apps))

        // Guest via HerdrUp.
        let herdrup = GuestPromptPresentation.header(
            for: .guest(name: "Maya", via: .herdrup),
            reader: .owner,
            mcpClientNames: apps
        )
        XCTAssertEqual(herdrup, GuestPromptHeader(name: "Maya", how: "via HerdrUp", initial: "M"))
        XCTAssertEqual(herdrup?.accessibilityPrefix(time: "12:16"), "Maya, via HerdrUp, 12:16")

        // Guest via MCP with known unique app.
        let knownMcp = GuestPromptPresentation.header(
            for: .guest(name: "Noor", via: .mcp),
            reader: .owner,
            mcpClientNames: apps
        )
        XCTAssertEqual(knownMcp, GuestPromptHeader(name: "Noor", how: "via Orca", initial: "N"))
        XCTAssertEqual(knownMcp?.accessibilityPrefix(time: "12:16"), "Noor, via Orca, 12:16")

        // Guest via MCP with unknown / ambiguous app -> "via AI app".
        let unknownMcp = GuestPromptPresentation.header(
            for: .guest(name: "Kira", via: .mcp),
            reader: .owner,
            mcpClientNames: apps
        )
        XCTAssertEqual(unknownMcp, GuestPromptHeader(name: "Kira", how: "via AI app", initial: "K"))
        XCTAssertEqual(unknownMcp?.accessibilityPrefix(time: "12:21"), "Kira, via AI app, 12:21")
    }

    func testGuestReaderHeadersAndMeRule() {
        let reader = GuestPromptReader.guest(name: "Maya", ownerName: "Ren")
        let apps = ["Noor": "Orca", "Maya": "Orca"]

        // Guest's own messages stay on the right (including same-name rule).
        XCTAssertNil(GuestPromptPresentation.header(for: .guest(name: "Maya", via: .herdrup), reader: reader, mcpClientNames: apps))
        // An AI app's connection may carry the reader's name: still not the reader's own message.
        XCTAssertEqual(
            GuestPromptPresentation.header(for: .guest(name: "Maya", via: .mcp), reader: reader, mcpClientNames: apps),
            GuestPromptHeader(name: "Maya", how: "via AI app", initial: "M")
        )

        // Owner goes on the left with name and time only (no "via").
        let ownerHeader = GuestPromptPresentation.header(for: .owner, reader: reader, mcpClientNames: apps)
        XCTAssertEqual(ownerHeader, GuestPromptHeader(name: "Ren", how: nil, initial: "R"))
        XCTAssertEqual(ownerHeader?.accessibilityPrefix(time: "12:10"), "Ren, 12:10")

        // Other guest via HerdrUp.
        let otherHerdrup = GuestPromptPresentation.header(
            for: .guest(name: "Lina", via: .herdrup),
            reader: reader,
            mcpClientNames: apps
        )
        XCTAssertEqual(otherHerdrup, GuestPromptHeader(name: "Lina", how: "via HerdrUp", initial: "L"))

        // Other guest via MCP: guest reader never uses the owner's app name map.
        let otherMcp = GuestPromptPresentation.header(
            for: .guest(name: "Noor", via: .mcp),
            reader: reader,
            mcpClientNames: apps
        )
        XCTAssertEqual(otherMcp, GuestPromptHeader(name: "Noor", how: "via AI app", initial: "N"))
    }

    // MARK: - Seeded random test for the label parser

    func testSeededRandomLegacyLabelParser() {
        struct SplitMix64 {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9e3779b97f4a7c15
                var z = state
                z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
                z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
                return z ^ (z >> 31)
            }
            mutating func int(in range: ClosedRange<Int>) -> Int {
                let span = UInt64(range.upperBound - range.lowerBound + 1)
                return range.lowerBound + Int(next() % span)
            }
        }

        var rng = SplitMix64(state: 0x2026_1231_C0FFEE)
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_ .")
        let nonSpace = Array("abcdefghijklmnopqrstuvwxyz0123456789")

        func randomString(length: Int, chars: [Character]) -> String {
            String((0..<length).map { _ in chars[rng.int(in: 0...(chars.count - 1))] })
        }

        for _ in 0..<250 {
            let mode = rng.int(in: 0...4)
            let body = randomString(length: rng.int(in: 0...40), chars: alphabet)
                + (rng.int(in: 0...1) == 1 ? "\nsecond line" : "")
            switch mode {
            case 0:
                // Valid 1..64 char label with at least one non-space char.
                let len = rng.int(in: 1...64)
                var labelChars = (0..<len).map { _ in alphabet[rng.int(in: 0...(alphabet.count - 1))] }
                labelChars[rng.int(in: 0...(len - 1))] = nonSpace[rng.int(in: 0...(nonSpace.count - 1))]
                let label = String(labelChars)
                let input = "\(label) (via MCP): \(body)"
                let res = GuestPromptAttribution.normalize(rawAuthor: "owner", authorName: nil, authorVia: nil, text: input)
                XCTAssertEqual(res.author, .guest(name: label.trimmingCharacters(in: .whitespacesAndNewlines), via: .mcp), "input: \(input)")
                XCTAssertEqual(res.text, body)
            case 1:
                // Label longer than 64 chars -> stays owner.
                let len = rng.int(in: 65...96)
                let label = randomString(length: len, chars: nonSpace)
                let input = "\(label) (via MCP): \(body)"
                let res = GuestPromptAttribution.normalize(rawAuthor: "owner", authorName: nil, authorVia: nil, text: input)
                XCTAssertEqual(res.author, .owner)
                XCTAssertEqual(res.text, input)
            case 2:
                // Newline before marker -> stays owner.
                let before = randomString(length: rng.int(in: 1...20), chars: nonSpace)
                let after = randomString(length: rng.int(in: 1...20), chars: nonSpace)
                let input = "\(before)\n\(after) (via MCP): \(body)"
                let res = GuestPromptAttribution.normalize(rawAuthor: "owner", authorName: nil, authorVia: nil, text: input)
                XCTAssertEqual(res.author, .owner)
                XCTAssertEqual(res.text, input)
            case 3:
                // Two markers on the same line -> first marker wins.
                let first = randomString(length: rng.int(in: 1...24), chars: nonSpace)
                let second = randomString(length: rng.int(in: 1...24), chars: nonSpace)
                let input = "\(first) (via MCP): \(second) (via MCP): \(body)"
                let res = GuestPromptAttribution.normalize(rawAuthor: "owner", authorName: nil, authorVia: nil, text: input)
                XCTAssertEqual(res.author, .guest(name: first, via: .mcp))
                XCTAssertEqual(res.text, "\(second) (via MCP): \(body)")
            default:
                // Plain text without marker -> stays owner.
                let input = randomString(length: rng.int(in: 0...80), chars: alphabet)
                let res = GuestPromptAttribution.normalize(rawAuthor: "owner", authorName: nil, authorVia: nil, text: input)
                XCTAssertEqual(res.author, .owner)
                XCTAssertEqual(res.text, input)
            }
        }
    }
}
