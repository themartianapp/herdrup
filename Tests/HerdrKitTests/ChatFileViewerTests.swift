import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HerdrKit

final class ChatFileViewerTests: XCTestCase {

    // MARK: - Helpers

    private final class MockRangeSource: ChatFileRangeSource, @unchecked Sendable {
        let supportsRange: Bool
        let statResult: Result<FileStatResult, Error>
        let rangeHandler: @Sendable (_ path: String, _ offset: UInt64, _ length: Int, _ version: String?) async throws -> FileRangeResult
        let legacyResult: Result<Data, Error>
        private let lock = NSLock()
        private var recordedRanges: [(offset: UInt64, length: Int, version: String?)] = []
        private var legacyCalls = 0

        init(
            supportsRange: Bool = true,
            statResult: Result<FileStatResult, Error> = .failure(ChatFileLoadError.notFound),
            rangeHandler: @escaping @Sendable (String, UInt64, Int, String?) async throws -> FileRangeResult = { _, _, _, _ in
                throw ChatFileLoadError.notFound
            },
            legacyResult: Result<Data, Error> = .failure(ChatFileError.unsupportedFileType)
        ) {
            self.supportsRange = supportsRange
            self.statResult = statResult
            self.rangeHandler = rangeHandler
            self.legacyResult = legacyResult
        }

        var supportsRangeRead: Bool { supportsRange }
        var ranges: [(offset: UInt64, length: Int, version: String?)] { lock.withLock { recordedRanges } }
        var legacyCallCount: Int { lock.withLock { legacyCalls } }

        func stat(path: String) async throws -> FileStatResult {
            try statResult.get()
        }

        func readRange(path: String, offset: UInt64, length: Int, version: String?) async throws -> FileRangeResult {
            lock.withLock { recordedRanges.append((offset, length, version)) }
            return try await rangeHandler(path, offset, length, version)
        }

        func readLegacy(path: String) async throws -> Data {
            lock.withLock { legacyCalls += 1 }
            return try legacyResult.get()
        }
    }

    private func makeRangeSource(
        bytes: Data,
        mime: String = "application/pdf",
        version: String = "v1",
        mutatingVersionAfterChunk: Int? = nil
    ) -> MockRangeSource {
        let stat = FileStatResult(
            path: "/work/report.pdf",
            name: "report.pdf",
            mime: mime,
            size: UInt64(bytes.count),
            modifiedUnixMs: 1_766_850_000_000,
            version: version
        )
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func next() -> Int { lock.withLock { n += 1; return n } }
        }
        let counter = Counter()
        return MockRangeSource(
            supportsRange: true,
            statResult: .success(stat),
            rangeHandler: { _, offset, length, reqVersion in
                let callIndex = counter.next()
                if let mutateAfter = mutatingVersionAfterChunk, callIndex > mutateAfter {
                    return FileRangeResult(
                        offset: offset,
                        bytesBase64: "",
                        eof: false,
                        size: UInt64(bytes.count),
                        version: "v2-changed"
                    )
                }
                if let reqVersion, reqVersion != version {
                    throw ChatFileLoadError.fileChanged
                }
                let start = Int(min(offset, UInt64(bytes.count)))
                let end = min(bytes.count, start + max(0, length))
                let slice = bytes.subdata(in: start..<end)
                return FileRangeResult(
                    offset: offset,
                    bytesBase64: slice.base64EncodedString(),
                    eof: end >= bytes.count,
                    size: UInt64(bytes.count),
                    version: version
                )
            }
        )
    }

    // MARK: - Kinds & Classification

    func testChatFileKindClassifiesAllSupportedExtensionsAndMimes() {
        XCTAssertEqual(ChatFileKind.classify(path: "reports/shop-report.pdf"), .pdf)
        XCTAssertEqual(ChatFileKind.classify(path: "charts/sales.svg"), .image)
        XCTAssertEqual(ChatFileKind.classify(path: "photos/hero.png"), .image)
        XCTAssertEqual(ChatFileKind.classify(path: "photos/pic.heic"), .image)
        XCTAssertEqual(ChatFileKind.classify(path: "data/orders.csv"), .sheet)
        XCTAssertEqual(ChatFileKind.classify(path: "data/orders.tsv"), .sheet)
        XCTAssertEqual(ChatFileKind.classify(path: "data/budget.xlsx"), .sheet)
        XCTAssertEqual(ChatFileKind.classify(path: "docs/proposal.docx"), .document)
        XCTAssertEqual(ChatFileKind.classify(path: "docs/memo.rtf"), .document)
        XCTAssertEqual(ChatFileKind.classify(path: "decks/review.pptx"), .slides)
        XCTAssertEqual(ChatFileKind.classify(path: "decks/demo.key"), .slides)
        XCTAssertEqual(ChatFileKind.classify(path: "audio/clip.mp3"), .audio)
        XCTAssertEqual(ChatFileKind.classify(path: "audio/voice.m4a"), .audio)
        XCTAssertEqual(ChatFileKind.classify(path: "audio/tone.wav"), .audio)
        XCTAssertEqual(ChatFileKind.classify(path: "video/studio.mp4"), .video)
        XCTAssertEqual(ChatFileKind.classify(path: "video/walkthrough.mov"), .video)
        XCTAssertEqual(ChatFileKind.classify(path: "site/index.html"), .page)
        XCTAssertEqual(ChatFileKind.classify(path: "Sources/App.swift"), .text)
        XCTAssertEqual(ChatFileKind.classify(path: "Makefile"), .text)
        XCTAssertEqual(ChatFileKind.classify(path: "dist/release.zip"), .archive)
        XCTAssertEqual(ChatFileKind.classify(path: "bin/firmware.bin"), .other)

        // MIME fallback when extension is absent
        XCTAssertEqual(ChatFileKind.classify(path: "download", mime: "application/pdf"), .pdf)
        XCTAssertEqual(ChatFileKind.classify(path: "download", mime: "audio/mpeg"), .audio)
        XCTAssertEqual(ChatFileKind.classify(path: "download", mime: "video/mp4"), .video)
        XCTAssertEqual(ChatFileKind.classify(path: "download", mime: "text/csv; charset=utf-8"), .sheet)
        XCTAssertEqual(ChatFileKind.classify(path: "download", mime: "application/octet-stream"), .other)
    }

    func testChatFileSubtitlesAndFormatting() {
        let now = Date(timeIntervalSince1970: 1_766_850_000)
        let pdf = ChatFile.fromPath(
            "reports/shop_report_december.pdf",
            size: 184_320,
            namedAt: Int64(now.timeIntervalSince1970 * 1000),
            paneId: "%1",
            hostId: "host-1"
        )
        XCTAssertEqual(pdf.title, "Shop report december")
        XCTAssertEqual(pdf.cardSubtitle(pageCount: 2), "PDF, 2 pages")
        XCTAssertEqual(pdf.cardSubtitle(pageCount: 1), "PDF, 1 page")
        XCTAssertEqual(pdf.cardSubtitle(), "PDF, 180 KB")
        XCTAssertEqual(pdf.startPageSubtitle(now: now), "PDF, today")

        let video = ChatFile.fromPath(
            "clips/studio-video.mp4",
            namedAt: Int64((now.timeIntervalSince1970 - 86_400) * 1000),
            paneId: "%1",
            hostId: "host-1"
        )
        XCTAssertEqual(video.cardSubtitle(durationSeconds: 42), "Video, 0:42")
        XCTAssertEqual(video.startPageSubtitle(durationSeconds: 42, now: now), "Video, 0:42, yesterday")
        XCTAssertEqual(ChatFile.formattedDuration(3661), "1:01:01")
    }

    func testExtractFromReplyFindsSafeFilesAndRejectsUnsafePaths() {
        let reply = """
        I prepared [Shop report December](reports/shop-report.pdf) and `data/orders.csv`.
        Ignore https://example.com/report.pdf, ../secret.pdf, .env, credentials.json, and /etc/passwd.
        Updated reports/shop-report.pdf again at the end.
        """
        let files = ChatFile.extractFromReply(
            text: reply,
            paneId: "%2",
            hostId: "host-1",
            namedAt: 1_766_850_000_000
        )
        XCTAssertEqual(files.map(\.path), ["reports/shop-report.pdf", "data/orders.csv"])
        XCTAssertEqual(files.first?.title, "Shop report December")
        XCTAssertEqual(files.first?.kind, .pdf)
        XCTAssertEqual(files.last?.kind, .sheet)
    }

    // MARK: - Wire Decoding

    func testServerCapabilitiesDecodesNewFlagsAndDefaultsToFalse() throws {
        let presentJSON = Data(#"{"fs_read_range":true,"agent_files":true}"#.utf8)
        let present = try JSONDecoder().decode(ServerCapabilities.self, from: presentJSON)
        XCTAssertTrue(present.fsReadRange)
        XCTAssertTrue(present.agentFiles)

        let absentJSON = Data(#"{}"#.utf8)
        let absent = try JSONDecoder().decode(ServerCapabilities.self, from: absentJSON)
        XCTAssertFalse(absent.fsReadRange)
        XCTAssertFalse(absent.agentFiles)
    }

    func testWireResultsDecodeStatRangeAndAgentFiles() throws {
        let statJSON = Data(#"{"path":"/work/a.pdf","name":"a.pdf","mime":"application/pdf","size":2048,"modified_unix_ms":1766850000000,"version":"ino1:2048:1766850000000"}"#.utf8)
        let stat = try JSONDecoder().decode(FileStatResult.self, from: statJSON)
        XCTAssertEqual(stat.size, 2048)
        XCTAssertEqual(stat.version, "ino1:2048:1766850000000")

        let rangeJSON = Data(#"{"offset":0,"bytes_base64":"JVBERi0xLjQ=","eof":true,"size":8,"version":"ino1:8:1"}"#.utf8)
        let range = try JSONDecoder().decode(FileRangeResult.self, from: rangeJSON)
        XCTAssertEqual(range.data, Data("%PDF-1.4".utf8))
        XCTAssertTrue(range.eof)

        let filesJSON = Data(#"{"files":[{"id":"f1","title":"Shop report","path":"/work/report.pdf","kind":"pdf","mime":"application/pdf","size":12345,"named_unix_ms":1766850000000,"exists":true}],"revision":7,"before":"cursor-1"}"#.utf8)
        let list = try JSONDecoder().decode(AgentFilesResult.self, from: filesJSON)
        XCTAssertEqual(list.revision, 7)
        XCTAssertEqual(list.before, "cursor-1")
        XCTAssertEqual(list.files.count, 1)
        let chatFile = ChatFile(item: list.files[0], paneId: "%1", hostId: "h1")
        XCTAssertEqual(chatFile.kind, .pdf)
        XCTAssertEqual(chatFile.size, 12345)
    }

    // MARK: - Reading, Ranges, Limits, Fallback & Broken Files

    func testReadAllAssemblesMultiChunkRangeRead() async throws {
        let payload = Data("%PDF-1.4\n".utf8) + Data(repeating: 0x41, count: 2500)
        let source = makeRangeSource(bytes: payload, mime: "application/pdf", version: "v1")
        let file = ChatFile.fromPath("/work/report.pdf", paneId: "%1", hostId: "h1")

        let loaded = try await ChatFileReader.readAll(file: file, source: source, chunkSize: 1000)
        XCTAssertEqual(loaded.data, payload)
        XCTAssertTrue(loaded.usedRangeAPI)
        XCTAssertEqual(loaded.version, "v1")
        XCTAssertEqual(source.ranges.count, 3)
        XCTAssertEqual(source.ranges.map(\.offset), [0, 1000, 2000])
        XCTAssertEqual(source.ranges.map(\.version), ["v1", "v1", "v1"])
    }

    func testReadAllDetectsFileChangedMidStream() async {
        let payload = Data("%PDF-1.4\n".utf8) + Data(repeating: 0x42, count: 2500)
        let source = makeRangeSource(bytes: payload, mime: "application/pdf", version: "v1", mutatingVersionAfterChunk: 1)
        let file = ChatFile.fromPath("/work/report.pdf", paneId: "%1", hostId: "h1")

        do {
            _ = try await ChatFileReader.readAll(file: file, source: source, chunkSize: 1000)
            XCTFail("Expected fileChanged error")
        } catch let error as ChatFileLoadError {
            XCTAssertEqual(error, .fileChanged)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testReadAllRefusesOversizedFileBeforeReadingRanges() async {
        let stat = FileStatResult(
            path: "/work/huge.pdf",
            name: "huge.pdf",
            mime: "application/pdf",
            size: 100 * 1024 * 1024,
            modifiedUnixMs: 1,
            version: "v1"
        )
        let source = MockRangeSource(supportsRange: true, statResult: .success(stat))
        let file = ChatFile.fromPath("/work/huge.pdf", paneId: "%1", hostId: "h1")

        do {
            _ = try await ChatFileReader.readAll(file: file, source: source)
            XCTFail("Expected tooLarge error")
        } catch let error as ChatFileLoadError {
            guard case .tooLarge(let limit, let actual) = error else {
                return XCTFail("Expected tooLarge, got \(error)")
            }
            XCTAssertEqual(limit, ChatFileLimits.default.maxPDFBytes)
            XCTAssertEqual(actual, 100 * 1024 * 1024)
            XCTAssertTrue(source.ranges.isEmpty, "Must not issue range reads when stat already exceeds limit")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testReadAllFallsBackToLegacyReaderWithLegacyLimits() async throws {
        let csvData = Data("Date,Product,Paid\n1 Dec,Gift box,45\n".utf8)
        let source = MockRangeSource(supportsRange: false, legacyResult: .success(csvData))
        let file = ChatFile.fromPath("data/orders.csv", paneId: "%1", hostId: "h1")

        let loaded = try await ChatFileReader.readAll(file: file, source: source)
        XCTAssertEqual(loaded.data, csvData)
        XCTAssertFalse(loaded.usedRangeAPI)
        XCTAssertEqual(source.legacyCallCount, 1)

        // Legacy host refusing PDF maps to clear upgrade message
        let pdfSource = MockRangeSource(supportsRange: false, legacyResult: .failure(ChatFileError.unsupportedFileType))
        let pdfFile = ChatFile.fromPath("reports/shop.pdf", paneId: "%1", hostId: "h1")
        do {
            _ = try await ChatFileReader.readAll(file: pdfFile, source: pdfSource)
            XCTFail("Expected unsupportedOnLegacyHost")
        } catch let error as ChatFileLoadError {
            XCTAssertEqual(error, .unsupportedOnLegacyHost(.pdf))
        }
    }

    func testValidateBytesRejectsBrokenPDFImageSVGAndBinaryText() {
        // Broken PDF
        XCTAssertThrowsError(
            try ChatFileReader.validateBytes(Data("NOT A PDF".utf8), kind: .pdf, path: "a.pdf", mime: "application/pdf")
        )
        // Broken PNG
        XCTAssertThrowsError(
            try ChatFileReader.validateBytes(Data("not png bytes".utf8), kind: .image, path: "a.png", mime: "image/png")
        )
        // Binary NUL in CSV
        XCTAssertThrowsError(
            try ChatFileReader.validateBytes(Data([0x41, 0x00, 0x42]), kind: .sheet, path: "a.csv", mime: "text/csv")
        )
        // Malformed SVG
        XCTAssertThrowsError(
            try ChatFileReader.validateBytes(Data("<not-svg>".utf8), kind: .image, path: "a.svg", mime: "image/svg+xml")
        )
        // Valid SVG with script is still parseable and sanitized by SVGDiagram (script stripped)
        let svgWithScript = #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 50"><script>alert(1)</script><rect width="100" height="50"/></svg>"#
        XCTAssertNoThrow(
            try ChatFileReader.validateBytes(Data(svgWithScript.utf8), kind: .image, path: "a.svg", mime: "image/svg+xml")
        )
        let sanitized = SVGDiagram.sanitize(svgWithScript)
        XCTAssertNotNil(sanitized)
        XCTAssertFalse(sanitized?.svg.contains("<script") ?? true)
    }

    // MARK: - Table Parser (CSV / TSV)

    func testTableParserHandlesQuotedCommasNewlinesEscapesAndBOM() throws {
        let csv = "\u{FEFF}Date,Product,Notes,Paid\r\n1 Dec,\"Gift box, large\",\"Line 1\nLine 2\",45\r\n2 Dec,\"Candle \"\"Gold\"\"\",Clean,25\r\n"
        let doc = try ChatTableParser.parseDelimited(data: Data(csv.utf8), filename: "orders.csv")
        XCTAssertFalse(doc.truncated)
        XCTAssertEqual(doc.sheets.count, 1)
        let sheet = doc.sheets[0]
        XCTAssertEqual(sheet.headers, ["Date", "Product", "Notes", "Paid"])
        XCTAssertEqual(sheet.rows.count, 2)
        XCTAssertEqual(sheet.rows[0], ["1 Dec", "Gift box, large", "Line 1\nLine 2", "45"])
        XCTAssertEqual(sheet.rows[1], ["2 Dec", "Candle \"Gold\"", "Clean", "25"])
    }

    func testTableParserDetectsTSVAndEnforcesLimits() throws {
        let tsv = "Name\tSold\nLarge\t96\nSmall\t71\n"
        let doc = try ChatTableParser.parseDelimited(data: Data(tsv.utf8), filename: "sales.tsv")
        XCTAssertEqual(doc.sheets[0].headers, ["Name", "Sold"])
        XCTAssertEqual(doc.sheets[0].rows, [["Large", "96"], ["Small", "71"]])

        let tightLimits = ChatFileLimits(maxTableRows: 2, maxTableColumns: 2, maxTableCells: 100)
        let manyRows = "A,B,C\n1,2,3\n4,5,6\n7,8,9\n"
        let limited = ChatTableParser.parse(text: manyRows, limits: tightLimits)
        XCTAssertTrue(limited.truncated)
        XCTAssertEqual(limited.sheets[0].headers, ["A", "B"])
        XCTAssertLessThanOrEqual(limited.sheets[0].rows.count, 2)
    }

    func testTableParserRejectsBinaryData() {
        let binary = Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x14])
        XCTAssertThrowsError(try ChatTableParser.parseDelimited(data: binary, filename: "corrupt.csv"))
    }

    func testTableParserCapsGiantSingleCell() {
        let huge = String(repeating: "A", count: 50_000)
        let doc = ChatTableParser.parse(text: "col\n\(huge)\n")
        XCTAssertTrue(doc.truncated)
        XCTAssertEqual(doc.sheets.first?.rows.first?.first?.count, ChatFileLimits.default.maxTableCellChars)
    }

    func testValidateBytesRejectsZipBombsCountLiesAndTraversalBeforeQuickLook() throws {
        func makeZip(entries: [(name: String, uncompressed: UInt32)], declaredOverride: UInt16? = nil) -> Data {
            var d = Data()
            var offsets: [UInt32] = []
            for e in entries {
                offsets.append(UInt32(d.count))
                let nameBytes = Data(e.name.utf8)
                d.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
                d.append(contentsOf: [20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
                d.append(contentsOf: [0, 0, 0, 0])
                withUnsafeBytes(of: e.uncompressed.littleEndian) { d.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt16(nameBytes.count).littleEndian) { d.append(contentsOf: $0) }
                d.append(contentsOf: [0, 0])
                d.append(nameBytes)
            }
            let cdOffset = UInt32(d.count)
            for (idx, e) in entries.enumerated() {
                let nameBytes = Data(e.name.utf8)
                d.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
                d.append(contentsOf: [20, 0, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
                d.append(contentsOf: [0, 0, 0, 0])
                withUnsafeBytes(of: e.uncompressed.littleEndian) { d.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt16(nameBytes.count).littleEndian) { d.append(contentsOf: $0) }
                d.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
                withUnsafeBytes(of: offsets[idx].littleEndian) { d.append(contentsOf: $0) }
                d.append(nameBytes)
            }
            let cdSize = UInt32(d.count) - cdOffset
            let declared = declaredOverride ?? UInt16(entries.count)
            d.append(contentsOf: [0x50, 0x4B, 0x05, 0x06, 0, 0, 0, 0])
            withUnsafeBytes(of: declared.littleEndian) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: declared.littleEndian) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: cdSize.littleEndian) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: cdOffset.littleEndian) { d.append(contentsOf: $0) }
            d.append(contentsOf: [0, 0])
            return d
        }

        // Unpacked size bomb
        let bomb = makeZip(entries: [("word/document.xml", UInt32(200 * 1024 * 1024))])
        XCTAssertThrowsError(try ChatFileReader.validateBytes(
            bomb,
            kind: .document,
            path: "bomb.docx",
            mime: "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        ))

        // EOCD entry-count lie (declares 1, actually contains 4 when cap is 3)
        let tight = ChatFileLimits(maxZipEntries: 3, maxZipUnpackedBytes: 1024)
        let lie = makeZip(entries: [("a.xml", 10), ("b.xml", 10), ("c.xml", 10), ("d.xml", 10)], declaredOverride: 1)
        XCTAssertThrowsError(try ChatFileReader.validateBytes(
            lie,
            kind: .sheet,
            path: "lie.xlsx",
            mime: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            limits: tight
        ))

        // Path traversal inside archive
        let trav = makeZip(entries: [("../evil.txt", 10)])
        XCTAssertThrowsError(try ChatFileReader.validateBytes(
            trav,
            kind: .slides,
            path: "bad.pptx",
            mime: "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        ))

        // Valid OOXML passes
        let ok = makeZip(entries: [("word/document.xml", 256), ("[Content_Types].xml", 128)])
        XCTAssertNoThrow(try ChatFileReader.validateBytes(
            ok,
            kind: .document,
            path: "ok.docx",
            mime: "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        ))
    }

    func testReadAllSkipValidationAllowsSavingBrokenFile() async throws {
        let brokenPDF = Data("not-a-pdf-header".utf8)
        let source = makeRangeSource(bytes: brokenPDF, mime: "application/pdf")
        let file = ChatFile.fromPath("broken.pdf", paneId: "w1:p1", hostId: "h1")

        // Preview read rejects corrupted PDF.
        do {
            _ = try await ChatFileReader.readAll(file: file, source: source)
            XCTFail("Expected corrupted error for preview read")
        } catch let error as ChatFileLoadError {
            guard case .corrupted = error else {
                return XCTFail("Expected .corrupted, got \(error)")
            }
        }

        // Export read (`validate: false`) returns the raw bytes so Save/Share succeeds.
        let exported = try await ChatFileReader.readAll(file: file, source: source, validate: false)
        XCTAssertEqual(exported.data, brokenPDF)
    }

    func testSecretAndHiddenFilesBlockedForPreviewAndExport() async throws {
        let secretPaths = [
            ".env",
            ".env.local",
            ".env.production",
            "config/.env",
            "id_rsa",
            "id_rsa.pub",
            "id_ed25519",
            ".ssh/id_ed25519",
            "keys/server.pem",
            "keys/private.key",
            "tokens.json",
            "api-keys.json",
            "secrets.yaml",
            "credentials.json",
            ".npmrc",
            ".netrc",
        ]

        let payload = Data("SECRET=1".utf8)
        let source = makeRangeSource(bytes: payload, mime: "text/plain")

        for path in secretPaths {
            XCTAssertTrue(
                ChatFile.isBlockedSecretOrHiddenPath(path),
                "Expected secret/hidden path to be blocked: \(path)"
            )
            let file = ChatFile.fromPath(path, paneId: "w1:p1", hostId: "h1")
            // Preview read blocked.
            do {
                _ = try await ChatFileReader.readAll(file: file, source: source, validate: true)
                XCTFail("Expected preview read blocked for \(path)")
            } catch let error as ChatFileLoadError {
                XCTAssertEqual(error, .secretFileNotAllowed)
                XCTAssertFalse(error.allowsExport)
            }
            // Save/Share export read (`validate: false`) also blocked.
            do {
                _ = try await ChatFileReader.readAll(file: file, source: source, validate: false)
                XCTFail("Expected export read blocked for \(path)")
            } catch let error as ChatFileLoadError {
                XCTAssertEqual(error, .secretFileNotAllowed)
            }
        }

        // Non-secret file inside a dot-prefixed worktree cwd is still allowed when cwd matches.
        XCTAssertFalse(
            ChatFile.isBlockedSecretOrHiddenPath(
                "/work/.cache/wt/report.pdf",
                cwd: "/work/.cache/wt"
            )
        )
        // But .env inside that same worktree is still blocked.
        XCTAssertTrue(
            ChatFile.isBlockedSecretOrHiddenPath(
                "/work/.cache/wt/.env",
                cwd: "/work/.cache/wt"
            )
        )
    }

    func testReadTablePreviewBoundsLargeCSVWithoutLoadingWholeFile() async throws {
        // Synthesize a 256 KiB CSV and cap preview to 64 KiB to simulate a 23 MB CSV with 2 MiB cap.
        var csv = "id,name,value\n"
        for i in 1...8000 {
            csv += "\(i),row-\(i),val-\(i)\n"
        }
        let fullData = Data(csv.utf8)
        XCTAssertGreaterThan(fullData.count, 100_000)

        let source = makeRangeSource(bytes: fullData, mime: "text/csv")
        let file = ChatFile.fromPath("data/large.csv", paneId: "w1:p1", hostId: "h1")
        let preview = try await ChatFileReader.readTablePreview(
            file: file,
            source: source,
            maxPreviewBytes: 64 * 1024
        )
        XCTAssertTrue(preview.truncatedBySize)
        XCTAssertEqual(preview.totalBytes, UInt64(fullData.count))
        XCTAssertTrue(preview.document.truncated)
        XCTAssertNotNil(preview.document.truncationNote)
        let sheet = try XCTUnwrap(preview.document.sheets.first)
        XCTAssertEqual(sheet.headers, ["id", "name", "value"])
        XCTAssertGreaterThan(sheet.rows.count, 100)
        // Trimmed partial trailing line so every parsed row has all 3 columns.
        XCTAssertEqual(sheet.rows.last?.count, 3)
    }

    func testStreamToFileStreamsPDFAndFailsFastOnBadHeader() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("herdr-pdf-stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfData = Data("%PDF-1.7\n1 0 obj\n<<>>\nendobj\n%%EOF\n".utf8)
        let source = makeRangeSource(bytes: pdfData, mime: "application/pdf")
        let file = ChatFile.fromPath("reports/big.pdf", paneId: "w1:p1", hostId: "h1")
        let dest = dir.appendingPathComponent("big.pdf")

        let result = try await ChatFileReader.streamToFile(file: file, source: source, destinationURL: dest)
        XCTAssertEqual(result.size, UInt64(pdfData.count))
        XCTAssertEqual(try Data(contentsOf: dest), pdfData)

        let badSource = makeRangeSource(bytes: Data("NOT_A_PDF".utf8), mime: "application/pdf")
        let badDest = dir.appendingPathComponent("bad.pdf")
        do {
            _ = try await ChatFileReader.streamToFile(file: file, source: badSource, destinationURL: badDest)
            XCTFail("Expected corrupted error on non-PDF header")
        } catch let error as ChatFileLoadError {
            guard case .corrupted = error else {
                return XCTFail("Expected .corrupted, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: badDest.path))
    }

    // MARK: - RealTry2 Parity Regressions

    func testTechnicalTransportErrorsAreMappedToPlainSentences() async {
        let techErrors: [Error] = [
            NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(ECONNRESET),
                userInfo: [NSLocalizedDescriptionKey: "ssh: rejected: connect failed (\"open failed\")"]
            ),
            NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorNotConnectedToInternet,
                userInfo: [NSLocalizedDescriptionKey: "The Internet connection appears to be offline. Error Domain=NSURLErrorDomain Code=-1009"]
            ),
            NSError(
                domain: "HerdrBridge",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "herdr api-bridge --multi channel unavailable: no more sessions"]
            ),
        ]

        let file = ChatFile.fromPath("reports/summary.txt", paneId: "w1:p1", hostId: "h1")
        for err in techErrors {
            let source = MockRangeSource(supportsRange: true, statResult: .failure(err))
            do {
                _ = try await ChatFileReader.readAll(file: file, source: source)
                XCTFail("Expected error")
            } catch let loadError as ChatFileLoadError {
                let text = loadError.errorDescription ?? ""
                XCTAssertFalse(text.contains("ssh:"), "Technical text leaked: \(text)")
                XCTAssertFalse(text.contains("open failed"), "Technical text leaked: \(text)")
                XCTAssertFalse(text.contains("NSURLErrorDomain"), "Technical text leaked: \(text)")
                XCTAssertFalse(text.contains("api-bridge"), "Technical text leaked: \(text)")
                XCTAssertFalse(text.contains("no more sessions"), "Technical text leaked: \(text)")
                XCTAssertFalse(text.isEmpty)
            } catch {
                XCTFail("Expected ChatFileLoadError, got \(error)")
            }
        }
    }

    func testParseDelimitedShowsStartOfOversizedCSVInsteadOfFailing() throws {
        var csv = "id,name,value\n"
        for i in 1...400 {
            csv += "\(i),row-\(i),val-\(i)\n"
        }
        let fullData = Data(csv.utf8)
        let smallLimit = ChatFileLimits(maxSheetBytes: 512)
        XCTAssertGreaterThan(fullData.count, smallLimit.maxSheetBytes)

        let doc = try ChatTableParser.parseDelimited(
            data: fullData,
            filename: "huge.csv",
            limits: smallLimit
        )
        XCTAssertTrue(doc.truncated)
        XCTAssertNotNil(doc.truncationNote)
        let sheet = try XCTUnwrap(doc.sheets.first)
        XCTAssertEqual(sheet.headers, ["id", "name", "value"])
        XCTAssertGreaterThan(sheet.rows.count, 5)
        XCTAssertEqual(sheet.rows.last?.count, 3)
    }

    func testPercentEncodedSecretPathsAreBlocked() {
        let encodedSecrets = [
            "secrets%2Ejson",
            "config/secrets%2ejson",
            "%2Eenv",
            "dir/%2eenv.local",
            "keys/id%5Frsa",
            "certs/server%2Epem",
            "secrets.json?token=abc",
            "secrets%2Ejson#frag",
        ]
        for path in encodedSecrets {
            XCTAssertTrue(
                ChatFile.isBlockedSecretOrHiddenPath(path),
                "Expected percent-encoded secret path to be blocked: \(path)"
            )
        }
    }

    func testSymlinkToSecretFileRefusedAcrossAllRangeRoutes() async throws {
        let secretPayload = Data("API_KEY=super-secret\n".utf8)
        let secretStat = FileStatResult(
            path: "/work/.env",
            name: ".env",
            mime: "text/plain",
            size: UInt64(secretPayload.count),
            modifiedUnixMs: 1_766_850_000_000,
            version: "v-secret"
        )
        let source = MockRangeSource(
            supportsRange: true,
            statResult: .success(secretStat),
            rangeHandler: { _, _, _, _ in
                FileRangeResult(
                    offset: 0,
                    bytesBase64: secretPayload.base64EncodedString(),
                    eof: true,
                    size: UInt64(secretPayload.count),
                    version: "v-secret"
                )
            }
        )

        let textLink = ChatFile.fromPath("public-report.txt", paneId: "w1:p1", hostId: "h1")
        let csvLink = ChatFile.fromPath("public-table.csv", paneId: "w1:p1", hostId: "h1")

        // 1. readAll (preview & export)
        for validate in [true, false] {
            do {
                _ = try await ChatFileReader.readAll(file: textLink, source: source, validate: validate)
                XCTFail("Expected secretFileNotAllowed for readAll(validate: \(validate))")
            } catch let error as ChatFileLoadError {
                XCTAssertEqual(error, .secretFileNotAllowed)
            }
        }

        // 2. readTablePreview
        do {
            _ = try await ChatFileReader.readTablePreview(file: csvLink, source: source)
            XCTFail("Expected secretFileNotAllowed for readTablePreview")
        } catch let error as ChatFileLoadError {
            XCTAssertEqual(error, .secretFileNotAllowed)
        }

        // 3. streamToFile
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("herdr-sec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("out.txt")
        do {
            _ = try await ChatFileReader.streamToFile(file: textLink, source: source, destinationURL: dest)
            XCTFail("Expected secretFileNotAllowed for streamToFile")
        } catch let error as ChatFileLoadError {
            XCTAssertEqual(error, .secretFileNotAllowed)
        }

        // 4. readWindow without a pre-checked version must stat and refuse
        do {
            _ = try await ChatFileReader.readWindow(
                path: textLink.path,
                source: source,
                offset: 0,
                length: 64,
                version: nil
            )
            XCTFail("Expected secretFileNotAllowed for readWindow")
        } catch let error as ChatFileLoadError {
            XCTAssertEqual(error, .secretFileNotAllowed)
        }
    }

    /// Agents often work inside a hidden folder (a worktree under ~/.cache): their own files must open.
    func testResolvedPathInsideAHiddenWorkingFolderIsAllowed() async throws {
        let cwd = "/home/dev/.cache/worktrees/app"
        func stat(_ path: String) -> FileStatResult {
            FileStatResult(path: path, name: "clip.mp4", mime: "video/mp4", size: 8, modifiedUnixMs: 1, version: "v1")
        }
        XCTAssertNoThrow(try ChatFileReader.verifyResolvedStat(stat(cwd + "/out/clip.mp4"), cwd: cwd))
        XCTAssertThrowsError(try ChatFileReader.verifyResolvedStat(stat(cwd + "/.env"), cwd: cwd))
        XCTAssertThrowsError(try ChatFileReader.verifyResolvedStat(stat(cwd + "/.git/config"), cwd: cwd))
        XCTAssertThrowsError(try ChatFileReader.verifyResolvedStat(stat("/home/dev/.cache/other/clip.mp4"), cwd: cwd))

        let source = MockRangeSource(
            supportsRange: true,
            statResult: .success(stat(cwd + "/out/clip.mp4")),
            rangeHandler: { _, _, _, _ in
                FileRangeResult(offset: 0, bytesBase64: Data("12345678".utf8).base64EncodedString(), eof: true, size: 8, version: "v1")
            }
        )
        let window = try await ChatFileReader.readWindow(
            path: cwd + "/out/clip.mp4", source: source, offset: 0, length: 8, version: "v1", cwd: cwd
        )
        XCTAssertEqual(window.data, Data("12345678".utf8))
    }

    func testPlainErrorCategoriesAreDistinctAndFreeOfTechnicalText() {
        let connectionErr = ChatFileLoadError.from(URLError(.networkConnectionLost))
        XCTAssertEqual(connectionErr, .connectionLost)
        XCTAssertEqual(connectionErr.errorDescription, ChatFileLoadError.defaultConnectionLostMessage)

        let goneErr = ChatFileLoadError.from(POSIXError(.ENOENT))
        XCTAssertEqual(goneErr, .notFound)
        XCTAssertEqual(goneErr.errorDescription, ChatFileLoadError.defaultNotFoundMessage)

        let deniedErr = ChatFileLoadError.from(POSIXError(.EACCES))
        XCTAssertEqual(deniedErr, .permissionDenied)
        XCTAssertEqual(deniedErr.errorDescription, ChatFileLoadError.defaultPermissionDeniedMessage)

        let tooLargeErr = ChatFileLoadError.tooLarge(limitBytes: 10 * 1024 * 1024, actualBytes: 20 * 1024 * 1024)
        XCTAssertTrue((tooLargeErr.errorDescription ?? "").contains("preview limit"))

        let damagedErr = ChatFileLoadError.from(ChatFileLoadError.corrupted("Archive entry \"xl/sheet1.xml\" failed 0xdead"))
        XCTAssertEqual(damagedErr.errorDescription, ChatFileLoadError.defaultCorruptedMessage)

        let genericFallback = ChatFileLoadError.plainMessage(
            for: NSError(domain: "NSCocoaErrorDomain", code: 512, userInfo: [NSLocalizedDescriptionKey: "Error Domain=NSCocoaErrorDomain Code=512"]),
            fallback: "This file could not be saved."
        )
        XCTAssertEqual(genericFallback, "This file could not be saved.")

        let distinctMessages = Set([
            connectionErr.errorDescription ?? "",
            goneErr.errorDescription ?? "",
            deniedErr.errorDescription ?? "",
            ChatFileLoadError.secretFileNotAllowed.errorDescription ?? "",
            tooLargeErr.errorDescription ?? "",
            damagedErr.errorDescription ?? "",
        ])
        XCTAssertEqual(distinctMessages.count, 6)
    }
}
