import Foundation
import XCTest
@testable import HerdrKit

final class GramAgentFilesTests: XCTestCase {
    private func makeAgent(
        name: String?,
        pane: String,
        machineID: String? = nil,
        machineLabel: String? = nil,
        archived: Bool = false
    ) throws -> AgentInfo {
        var dict: [String: Any] = ["pane_id": pane]
        if let name { dict["name"] = name }
        if let machineID { dict["machine_id"] = machineID }
        if let machineLabel { dict["machine_label"] = machineLabel }
        if archived {
            dict["archived"] = ["archived_unix_ms": 1_700_000_000_000, "reason": "manual"]
            dict["terminal_id"] = "t-archived"
        }
        let data = try JSONSerialization.data(withJSONObject: dict)
        return try JSONDecoder().decode(AgentInfo.self, from: data)
    }

    private func file(_ name: String, size: UInt64 = 128, mime: String = "text/plain") -> GramFile {
        GramFile(name: name, size: size, mime: mime, sha256: "abc")
    }

    private func agentGram(
        _ id: String,
        from: String,
        file: GramFile? = nil,
        expiredFile: GramFile? = nil,
        text: String = "",
        machineLabel: String? = nil,
        createdUnixMs: UInt64 = 1_700_000_000_000
    ) -> GramMessage {
        GramMessage(
            id: id,
            direction: .agentToOwner,
            from: from,
            text: text,
            createdUnixMs: createdUnixMs,
            readByOwner: false,
            file: file,
            expiredFile: expiredFile,
            machineLabel: machineLabel
        )
    }

    private func ownerGram(
        _ id: String,
        to: String? = nil,
        grabbedBy: String? = nil,
        file: GramFile? = nil,
        text: String = "",
        createdUnixMs: UInt64 = 1_700_000_000_000
    ) -> GramMessage {
        GramMessage(
            id: id,
            direction: .ownerToAgent,
            from: "owner",
            to: to,
            text: text,
            grabbedBy: grabbedBy,
            createdUnixMs: createdUnixMs,
            readByOwner: true,
            file: file
        )
    }

    func testLocalAgentMatchesOwnAttachmentsAndIsolatesOtherAgentsAndHosts() throws {
        let local = try makeAgent(name: "herdr-app", pane: "w9:p1")
        let messages = [
            agentGram("g-from", from: "herdr-app", file: file("Reports/Release.md", mime: "text/markdown")),
            agentGram("g-from-case", from: "HERDR-APP", file: file("notes.txt")),
            agentGram("g-pane", from: "w9:p1", file: file("pane.log")),
            ownerGram("g-to", to: "herdr-app", file: file("spec.pdf", mime: "application/pdf")),
            ownerGram("g-grab", to: nil, grabbedBy: "herdr-app", file: file("claimed.png", mime: "image/png")),
            // Must NOT match:
            agentGram("g-no-file", from: "herdr-app", file: nil, text: "plain message"),
            agentGram("g-expired", from: "herdr-app", file: nil, expiredFile: file("old.zip")),
            ownerGram("g-queue-open", to: nil, grabbedBy: nil, file: file("unclaimed.txt")),
            agentGram("g-other-agent", from: "keephair", file: file("other.md")),
            ownerGram("g-other-to", to: "keephair", file: file("other-to.md")),
            agentGram("g-remote-prefix", from: "4b1e/herdr-app", file: file("remote.md"), machineLabel: "hetzner-1"),
            ownerGram("g-remote-to", to: "4b1e/herdr-app", file: file("remote-to.md")),
            agentGram("g-remote-label", from: "herdr-app", file: file("labeled.md"), machineLabel: "hetzner-1"),
        ]

        let matched = GramAgentFiles.filter(messages, for: local)
        XCTAssertEqual(matched.map(\.id), ["g-from", "g-from-case", "g-to", "g-grab"])
        let reused = try makeAgent(name: nil, pane: "w9:p1")
        XCTAssertTrue(GramAgentFiles.filter(messages, for: reused).isEmpty)
    }

    func testFederatedAgentMatchesOnlySameMachinePrefix() throws {
        let remote = try makeAgent(
            name: "4b1e/scout",
            pane: "4b1e/w1:p2",
            machineID: "4b1e",
            machineLabel: "hetzner-1"
        )
        let messages = [
            agentGram("g-fed-name", from: "4b1e/scout", file: file("report.md"), machineLabel: "hetzner-1"),
            agentGram("g-fed-pane", from: "4b1e/w1:p2", file: file("pane.txt"), machineLabel: "hetzner-1"),
            agentGram("g-fed-full", from: "4b1e/w1:p2/scout", file: file("full.txt"), machineLabel: "hetzner-1"),
            ownerGram("g-fed-to", to: "4b1e/scout", file: file("input.json", mime: "application/json")),
            ownerGram("g-fed-grab", to: nil, grabbedBy: "4b1e/scout", file: file("grab.csv")),
            // Must NOT match:
            agentGram("g-local-same-name", from: "scout", file: file("local.md")),
            agentGram("g-other-host", from: "mcb-air/scout", file: file("mac.md"), machineLabel: "mac"),
            agentGram("g-same-host-other-agent", from: "4b1e/builder", file: file("builder.md"), machineLabel: "hetzner-1"),
            ownerGram("g-local-to", to: "scout", file: file("local-to.md")),
        ]

        let matched = GramAgentFiles.filter(messages, for: remote)
        XCTAssertEqual(matched.map(\.id), ["g-fed-name", "g-fed-full", "g-fed-to", "g-fed-grab"])
    }

    func testNilAndArchivedAgentsHandleEmptyIdentitySafely() throws {
        let msg = agentGram("g1", from: "herdr-app", file: file("a.txt"))
        let emptyFrom = agentGram("g2", from: "", file: file("empty.txt"))
        XCTAssertTrue(GramAgentFiles.filter([msg, emptyFrom], for: nil).isEmpty)

        let archived = try makeAgent(name: "herdr-app", pane: "", archived: true)
        XCTAssertEqual(GramAgentFiles.filter([msg, emptyFrom], for: archived).map(\.id), ["g1"])
    }

    func testSearchMatchesFilenameMimeAndCaptionAcrossPagedInbox() throws {
        let agent = try makeAgent(name: "herdr-app", pane: "w9:p1")
        var inbox = GramInbox()
        let page1 = GramListAnswer(
            messages: [
                agentGram("g1", from: "herdr-app", file: file("screenshot.png", mime: "image/png"), text: "Latest build"),
                agentGram("g2", from: "keephair", file: file("Reports/Release.md", mime: "text/markdown")),
            ],
            digest: "d1",
            storeID: "s1",
            hasMore: true,
            unreadCount: 2
        )
        inbox.apply(page1)
        XCTAssertTrue(GramAgentFiles.filter(inbox.messages, for: agent, query: "Release").isEmpty)

        let page2 = GramListAnswer(
            messages: [
                agentGram("g3", from: "herdr-app", file: file("Reports/Release.md", mime: "text/markdown"), text: "Quarterly notes"),
            ],
            digest: nil,
            storeID: "s1",
            hasMore: false,
            unreadCount: 2
        )
        XCTAssertTrue(inbox.appendPage(page2, generation: inbox.generation))
        XCTAssertEqual(GramAgentFiles.filter(inbox.messages, for: agent, query: "  release  ").map(\.id), ["g3"])
        XCTAssertEqual(GramAgentFiles.filter(inbox.messages, for: agent, query: "quarterly").map(\.id), ["g3"])
        XCTAssertEqual(GramAgentFiles.filter(inbox.messages, for: agent, query: "image/png").map(\.id), ["g1"])
        // Never marks messages read during filtering/paging.
        XCTAssertEqual(inbox.unreadCount, 2)
    }

    func testPreviewKindBoundsPrefetchSizesAndTypes() {
        XCTAssertEqual(GramAgentFiles.previewKind(for: file("photo.png", size: 1024, mime: "image/png")), .image)
        XCTAssertEqual(GramAgentFiles.previewKind(for: file("huge.png", size: GramImagePreview.maxPrefetchBytes + 1, mime: "image/png")), .metadata)
        XCTAssertEqual(GramAgentFiles.previewKind(for: file("diagram.svg", size: 512, mime: "image/svg+xml")), .metadata)

        XCTAssertEqual(GramAgentFiles.previewKind(for: file("Release.md", size: 512, mime: "text/markdown")), .text)
        XCTAssertEqual(GramAgentFiles.previewKind(for: file("config.json", size: 512, mime: "application/json")), .text)
        XCTAssertEqual(GramAgentFiles.previewKind(for: file("main.swift", size: 512, mime: "application/octet-stream")), .text)
        XCTAssertEqual(GramAgentFiles.previewKind(for: file("huge.log", size: GramAgentFiles.maxTextSnippetBytes + 1, mime: "text/plain")), .metadata)
        XCTAssertEqual(GramAgentFiles.previewKind(for: file("empty.txt", size: 0, mime: "text/plain")), .metadata)

        XCTAssertEqual(GramAgentFiles.previewKind(for: file("deck.pdf", size: 1024, mime: "application/pdf")), .metadata)
        XCTAssertEqual(GramAgentFiles.previewKind(for: file("archive.zip", size: 1024, mime: "application/zip")), .metadata)
    }

    func testTextSnippetHandlesMultilineTruncationUTF8AndBinary() {
        let md = Data("\n  # Release notes  \n\n  **Conversation tools**   are ready.\nThird line ignored\n".utf8)
        XCTAssertEqual(GramAgentFiles.textSnippet(from: md), "# Release notes\n**Conversation tools** are ready.")

        let long = Data((String(repeating: "a", count: 220)).utf8)
        let clipped = GramAgentFiles.textSnippet(from: long, maxLines: 2, maxChars: 20)
        XCTAssertEqual(clipped?.count, 20)
        XCTAssertTrue(clipped?.hasSuffix("…") == true)

        // Multi-byte UTF-8 character cut at the 4096-byte inspect boundary still decodes cleanly.
        var boundary = Data(repeating: UInt8(ascii: "x"), count: GramAgentFiles.maxSnippetInspectBytes - 1)
        boundary.append(contentsOf: "é".utf8) // 2 bytes: split across 4096
        XCTAssertNotNil(GramAgentFiles.textSnippet(from: boundary))

        // Binary NUL byte rejected -> nil (triggers metadata fallback).
        XCTAssertNil(GramAgentFiles.textSnippet(from: Data([0x50, 0x4B, 0x00, 0x04])))
        XCTAssertNil(GramAgentFiles.textSnippet(from: Data("   \n\t\n ".utf8)))
    }

    func testFileTypeLabelFormatting() {
        XCTAssertEqual(GramAgentFiles.fileTypeLabel(for: file("Reports/Release.md", mime: "text/markdown")), "MD")
        XCTAssertEqual(GramAgentFiles.fileTypeLabel(for: file("README", mime: "text/plain")), "TEXT")
        XCTAssertEqual(GramAgentFiles.fileTypeLabel(for: file("blob", mime: "application/pdf")), "PDF")
        XCTAssertEqual(GramAgentFiles.fileTypeLabel(for: file("blob", mime: "application/octet-stream")), "FILE")
    }
}
