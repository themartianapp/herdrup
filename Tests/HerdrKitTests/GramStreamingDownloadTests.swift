import Foundation
import XCTest
@testable import HerdrKit

final class GramStreamingDownloadTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gram-stream-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func directoryEntries() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
    }

    func testStreamingDownloadAssemblesChunksInOrderAndReportsProgress() async throws {
        let file = Data((0..<1_200_000).map { UInt8($0 % 251) })
        let piece = HerdrClient.gramMaxChunkBytes
        let transport = RecordingTransport { method, params in
            let offset = params["offset"] as? Int ?? -1
            guard method == "gram.get_file_chunk", params["id"] as? String == "vid1", offset >= 0 else {
                return #"{"id":"x","error":{"code":"invalid_params","message":"bad"}}"#
            }
            let bytes = file[min(offset, file.count)..<min(offset + piece, file.count)]
            return #"{"id":"x","result":{"type":"gram_file_chunk","name":"demo.mp4","mime":"video/mp4","size":\#(file.count),"sha256":"abc","offset":\#(offset),"data_base64":"\#(Data(bytes).base64EncodedString())"}}"#
        }
        let destination = tempDir.appendingPathComponent("demo.mp4")
        let progressLock = NSLock()
        var reported: [(Int, Int)] = []

        let result = try await HerdrClient(transport: transport).gramDownloadFile(
            id: "vid1",
            to: destination,
            expectedSize: UInt64(file.count),
            isGuest: false
        ) { received, total in
            progressLock.withLock { reported.append((received, total)) }
        }

        XCTAssertEqual(result.name, "demo.mp4")
        XCTAssertEqual(result.mime, "video/mp4")
        XCTAssertEqual(result.size, file.count)
        XCTAssertEqual(try Data(contentsOf: destination), file)
        XCTAssertEqual(transport.requests.map { $0.params["offset"] as? Int }, [0, piece, 2 * piece])
        XCTAssertEqual(reported.map(\.0), [piece, 2 * piece, file.count])
        XCTAssertEqual(reported.map(\.1), [file.count, file.count, file.count])
        XCTAssertEqual(try directoryEntries(), ["demo.mp4"], "No .part files may remain after atomic rename")
    }

    func testStreamingDownloadRejectsOutOfOrderOffsetAndDeletesPartialFile() async throws {
        let transport = RecordingTransport { _, params in
            let offset = params["offset"] as? Int ?? 0
            // First chunk is valid (4 bytes at offset 0); second chunk lies about its offset.
            let replyOffset = offset == 0 ? 0 : offset + 2
            let bytes = Data([1, 2, 3, 4])
            return #"{"id":"x","result":{"type":"gram_file_chunk","name":"clip.mp4","mime":"video/mp4","size":8,"sha256":"x","offset":\#(replyOffset),"data_base64":"\#(bytes.base64EncodedString())"}}"#
        }
        let destination = tempDir.appendingPathComponent("clip.mp4")

        do {
            _ = try await HerdrClient(transport: transport)
                .gramDownloadFileChunked(id: "m1", to: destination, expectedSize: 8)
            XCTFail("Out-of-order chunk offset must fail")
        } catch GramError.invalidFileData {}

        XCTAssertEqual(try directoryEntries(), [], "Partial file must be deleted on chunk ordering error")
    }

    func testStreamingDownloadRejectsSizeMismatchAndDeletesPartialFile() async throws {
        let transport = RecordingTransport { _, params in
            let offset = params["offset"] as? Int ?? 0
            let declaredSize = offset == 0 ? 8 : 12
            let bytes = Data([1, 2, 3, 4])
            return #"{"id":"x","result":{"type":"gram_file_chunk","name":"clip.mp4","mime":"video/mp4","size":\#(declaredSize),"sha256":"x","offset":\#(offset),"data_base64":"\#(bytes.base64EncodedString())"}}"#
        }
        let destination = tempDir.appendingPathComponent("clip.mp4")

        do {
            _ = try await HerdrClient(transport: transport)
                .gramDownloadFileChunked(id: "m1", to: destination)
            XCTFail("Mid-stream size change must fail")
        } catch GramError.invalidFileData {}

        XCTAssertEqual(try directoryEntries(), [], "Partial file must be deleted on size mismatch")
    }

    func testStreamingDownloadRejectsExpectedSizeOverLimit() async throws {
        let transport = RecordingTransport { _, _ in
            XCTFail("Should not contact transport when expectedSize exceeds gramMaxFileBytes")
            return ""
        }
        let destination = tempDir.appendingPathComponent("huge.mp4")

        do {
            _ = try await HerdrClient(transport: transport).gramDownloadFile(
                id: "m1",
                to: destination,
                expectedSize: UInt64(HerdrClient.gramMaxFileBytes) + 1
            )
            XCTFail("Expected size over 100 MiB must be rejected")
        } catch GramError.invalidFileData {}

        XCTAssertEqual(transport.requests.count, 0)
        XCTAssertEqual(try directoryEntries(), [])
    }

    func testStreamingDownloadCancellationRemovesPartialFile() async throws {
        final class BlockingChunkTransport: HerdrTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            private var chunk2Started: CheckedContinuation<Void, Never>?
            private var chunk2Blocked: CheckedContinuation<String, Error>?

            func waitForSecondChunk() async {
                await withCheckedContinuation { cont in
                    lock.withLock {
                        if calls >= 2 {
                            cont.resume()
                        } else {
                            chunk2Started = cont
                        }
                    }
                }
            }

            func roundTrip(_ requestLine: String) async throws -> String {
                let callIndex = lock.withLock { () -> Int in
                    calls += 1
                    return calls
                }
                if callIndex == 1 {
                    let bytes = Data(repeating: 0xAB, count: 16)
                    return #"{"id":"x","result":{"type":"gram_file_chunk","name":"movie.mp4","mime":"video/mp4","size":32,"sha256":"x","offset":0,"data_base64":"\#(bytes.base64EncodedString())"}}"#
                }
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        let startCont: CheckedContinuation<Void, Never>? = lock.withLock {
                            chunk2Blocked = cont
                            let s = chunk2Started
                            chunk2Started = nil
                            return s
                        }
                        startCont?.resume()
                    }
                } onCancel: {
                    let blocked: CheckedContinuation<String, Error>? = lock.withLock {
                        let c = chunk2Blocked
                        chunk2Blocked = nil
                        return c
                    }
                    blocked?.resume(throwing: CancellationError())
                }
            }

            func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
                AsyncThrowingStream { $0.finish() }
            }
        }

        let transport = BlockingChunkTransport()
        let destination = tempDir.appendingPathComponent("movie.mp4")
        let client = HerdrClient(transport: transport)

        let task = Task {
            try await client.gramDownloadFileChunked(id: "m1", to: destination, expectedSize: 32)
        }
        await transport.waitForSecondChunk()
        // Partial file exists while chunk 2 is in flight.
        let midEntries = try directoryEntries()
        XCTAssertTrue(midEntries.contains { $0.hasSuffix(".part") }, "Expected a .part file during download: \(midEntries)")

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled download must throw CancellationError")
        } catch is CancellationError {}

        XCTAssertEqual(try directoryEntries(), [], "Cancellation must remove the partial file and leave no destination")
    }

    func testStreamingDownloadOwnerFallsBackToGramGetFileOnOlderDaemon() async throws {
        let payload = Data("legacy-daemon-bytes".utf8)
        let transport = RecordingTransport { method, _ in
            if method == "gram.get_file_chunk" {
                return #"{"id":"x","error":{"code":"invalid_request","message":"unknown variant `gram.get_file_chunk`, expected one of ..."}}"#
            }
            if method == "gram.get_file" {
                return #"{"id":"x","result":{"type":"gram_file_content","name":"old.mp4","mime":"video/mp4","size":\#(payload.count),"sha256":"x","data_base64":"\#(payload.base64EncodedString())"}}"#
            }
            return #"{"id":"x","error":{"code":"unexpected","message":"unexpected"}}"#
        }
        let destination = tempDir.appendingPathComponent("old.mp4")

        let result = try await HerdrClient(transport: transport).gramDownloadFile(
            id: "m1",
            to: destination,
            expectedSize: UInt64(payload.count),
            isGuest: false
        )

        XCTAssertEqual(result.name, "old.mp4")
        XCTAssertEqual(result.mime, "video/mp4")
        XCTAssertEqual(result.size, payload.count)
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        XCTAssertEqual(transport.requests.map(\.method), ["gram.get_file_chunk", "gram.get_file"])
        XCTAssertEqual(try directoryEntries(), ["old.mp4"])
    }

    func testStreamingDownloadOwnerFallsBackOnUnknownMethodCode() async throws {
        let payload = Data("unknown-method-fallback".utf8)
        let transport = RecordingTransport { method, _ in
            if method == "gram.get_file_chunk" {
                return #"{"id":"x","error":{"code":"unknown_method","message":"unknown method"}}"#
            }
            if method == "gram.get_file" {
                return #"{"id":"x","result":{"type":"gram_file_content","name":"old.png","mime":"image/png","size":\#(payload.count),"sha256":"x","data_base64":"\#(payload.base64EncodedString())"}}"#
            }
            return #"{"id":"x","error":{"code":"unexpected","message":"unexpected"}}"#
        }
        let destination = tempDir.appendingPathComponent("old.png")

        let result = try await HerdrClient(transport: transport).gramDownloadFile(
            id: "m1",
            to: destination,
            expectedSize: UInt64(payload.count),
            isGuest: false
        )

        XCTAssertEqual(result.size, payload.count)
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        XCTAssertEqual(transport.requests.map(\.method), ["gram.get_file_chunk", "gram.get_file"])
    }

    func testStreamingDownloadOwnerDoesNotFallBackOnGenuineInvalidRequest() async throws {
        let transport = RecordingTransport { _, _ in
            #"{"id":"x","error":{"code":"invalid_request","message":"offset out of bounds"}}"#
        }
        let destination = tempDir.appendingPathComponent("bad.mp4")

        do {
            _ = try await HerdrClient(transport: transport).gramDownloadFile(
                id: "m1",
                to: destination,
                expectedSize: 10,
                isGuest: false
            )
            XCTFail("Genuine invalid_request must not silently retry via gram.get_file")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "invalid_request")
        }

        XCTAssertEqual(transport.requests.map(\.method), ["gram.get_file_chunk"])
        XCTAssertEqual(try directoryEntries(), [])
    }

    func testStreamingDownloadRespectsCallerMaxBytesCapAndDeletesPartialFile() async throws {
        let bytes = Data(repeating: 0xAA, count: 16)
        let transport = RecordingTransport { _, _ in
            #"{"id":"x","result":{"type":"gram_file_chunk","name":"huge.png","mime":"image/png","size":10485760,"sha256":"x","offset":0,"data_base64":"\#(bytes.base64EncodedString())"}}"#
        }
        let destination = tempDir.appendingPathComponent("huge.png")

        do {
            _ = try await HerdrClient(transport: transport).gramDownloadFile(
                id: "m1",
                to: destination,
                maxBytes: Int(GramImagePreview.maxPrefetchBytes)
            )
            XCTFail("File exceeding caller maxBytes cap must fail with GramError.fileTooLarge")
        } catch GramError.fileTooLarge {}

        XCTAssertEqual(transport.requests.count, 1, "Must stop after inspecting chunk 0 size")
        XCTAssertEqual(try directoryEntries(), [], "Partial file must be deleted when capped")
    }

    func testStreamingDownloadGuestDoesNotFallBackToGramGetFile() async throws {
        let transport = RecordingTransport { _, _ in
            #"{"id":"x","error":{"code":"invalid_request","message":"unknown method"}}"#
        }
        let destination = tempDir.appendingPathComponent("guest.mp4")

        do {
            _ = try await HerdrClient(transport: transport).gramDownloadFile(
                id: "m1",
                to: destination,
                expectedSize: 10,
                isGuest: true
            )
            XCTFail("Guest must not fall back to gram.get_file")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "invalid_request")
        }

        XCTAssertEqual(transport.requests.map(\.method), ["gram.get_file_chunk"])
        XCTAssertEqual(try directoryEntries(), [])
    }

    func testStreamingDownloadHandlesZeroByteFile() async throws {
        let transport = RecordingTransport { _, _ in
            #"{"id":"x","result":{"type":"gram_file_chunk","name":"empty.bin","mime":"application/octet-stream","size":0,"sha256":"x","offset":0,"data_base64":""}}"#
        }
        let destination = tempDir.appendingPathComponent("empty.bin")

        let result = try await HerdrClient(transport: transport)
            .gramDownloadFileChunked(id: "m0", to: destination, expectedSize: 0)

        XCTAssertEqual(result.size, 0)
        XCTAssertEqual(try Data(contentsOf: destination), Data())
        XCTAssertEqual(try directoryEntries(), ["empty.bin"])
    }

    @MainActor
    func testGramDownloadStoreFetchReportsCoalescedMonotonicProgress() async throws {
        let store = GramDownloadStore()
        var reportFn: GramDownloadStore.Report?
        var finishContinuation: CheckedContinuation<GramDownloadStore.Fetched, Error>?
        var seen: [(Int, Int)] = []

        let transfer: GramDownloadStore.Transfer = { report in
            reportFn = report
            return try await withCheckedThrowingContinuation { cont in
                finishContinuation = cont
            }
        }

        let task = Task { @MainActor in
            try await store.fetch(id: "vid1", expectedBytes: 1000, onProgress: { received, total in
                seen.append((received, total))
            }, transfer: transfer)
        }

        while reportFn == nil { await Task.yield() }
        reportFn?(100, nil)
        reportFn?(102, nil) // < 1% step, coalesced
        reportFn?(50, nil)  // backwards, ignored
        reportFn?(500, nil)
        reportFn?(1000, nil)

        // Let the MainActor progress tasks drain before completing.
        for _ in 0..<10 { await Task.yield() }

        finishContinuation?.resume(returning: ("demo.mp4", "video/mp4", Data(), nil))
        _ = try await task.value

        XCTAssertEqual(seen.map(\.0), [100, 500, 1000])
        XCTAssertEqual(seen.map(\.1), [1000, 1000, 1000])
    }

    func testFailureMessageIncludesPlainTransportReason() {
        XCTAssertEqual(
            GramDownloadStore.failureMessage(
                for: APIError(code: "not_found", message: "expired"),
                purpose: .open
            ),
            "Couldn't open the file: expired"
        )
        XCTAssertEqual(
            GramDownloadStore.failureMessage(
                for: TransportError.closedBeforeResponse,
                purpose: .open
            ),
            "Couldn't open the file: the connection dropped."
        )
        XCTAssertEqual(
            GramDownloadStore.failureMessage(
                for: TransportError.writeFailed(errno: EPIPE),
                purpose: .save
            ),
            "Couldn't save the file: the connection dropped."
        )
        XCTAssertEqual(
            GramDownloadStore.failureMessage(
                for: TransportError.requestTimedOut(host: "relay.example"),
                purpose: .open
            ),
            "Couldn't open the file: the machine stopped answering."
        )
        XCTAssertEqual(
            GramDownloadStore.failureMessage(
                for: TransportError.connectTimedOut(host: "box.ts.net", onTailnet: true),
                purpose: .save
            ),
            "Couldn't save the file: the machine stopped answering."
        )
        XCTAssertEqual(
            GramDownloadStore.failureMessage(
                for: TransportError.daemonUnavailable(host: "box"),
                purpose: .open
            ),
            "Couldn't open the file: the machine stopped answering."
        )
        XCTAssertEqual(
            GramDownloadStore.failureMessage(for: GramError.invalidFileData, purpose: .save),
            "Couldn't save the file."
        )

        // Non-drop transport failures must never claim "the connection dropped".
        let nonDropErrors: [TransportError] = [
            .hostKeyRejected(host: "box", fingerprint: "SHA256:abc"),
            .herdrNotInstalled(host: "box"),
            .herdrIncompatible(host: "box"),
            .passwordAuthUnsupported(host: "box"),
            .authenticationFailed(host: "box"),
            .requestTooLarge(bytes: 200_000, max: 100_000),
            .pathTooLong("/very/long/path"),
        ]
        for error in nonDropErrors {
            let message = GramDownloadStore.failureMessage(for: error, purpose: .open)
            XCTAssertFalse(
                message.contains("connection dropped"),
                "Unexpected 'connection dropped' for \(error): \(message)"
            )
            XCTAssertTrue(message.hasPrefix("Couldn't open the file"))
        }
    }

    @MainActor
    func testOwnerDownloadStreamsChunkedWithoutExpectedSizeIntoCache() async throws {
        let file = Data((0..<1_100_000).map { UInt8(($0 &* 31) % 251) })
        let piece = HerdrClient.gramMaxChunkBytes
        let transport = RecordingTransport { method, params in
            let offset = params["offset"] as? Int ?? -1
            guard method == "gram.get_file_chunk", params["id"] as? String == "big1", offset >= 0 else {
                return #"{"id":"x","error":{"code":"invalid_params","message":"bad"}}"#
            }
            let bytes = file[min(offset, file.count)..<min(offset + piece, file.count)]
            return #"{"id":"x","result":{"type":"gram_file_chunk","name":"final.mp4","mime":"application/octet-stream","size":\#(file.count),"offset":\#(offset),"data_base64":"\#(Data(bytes).base64EncodedString())"}}"#
        }
        let client = HerdrClient(transport: transport)
        let store = GramDownloadStore()
        let cacheRoot = tempDir.appendingPathComponent("cache", isDirectory: true)
        let staged = tempDir.appendingPathComponent("staged.bin")

        let started = store.start(id: "big1", purpose: .open, expectedBytes: file.count) { report in
            defer { try? FileManager.default.removeItem(at: staged) }
            let (name, mime, _) = try await client.gramDownloadFile(
                id: "big1",
                to: staged,
                expectedSize: nil,
                isGuest: false,
                onProgress: { received, total in report(received, total > 0 ? total : nil) }
            )
            let cached = GramFileCache.store(movingFile: staged, id: "big1", name: name, mime: mime, in: cacheRoot)
            return (name, mime, Data(), cached)
        }
        XCTAssertTrue(started)
        let wait = store.join(id: "big1")
        let fetched = try await wait()
        XCTAssertNotNil(fetched)
        XCTAssertEqual(fetched?.name, "final.mp4")
        XCTAssertEqual(fetched?.mime, "application/octet-stream")
        XCTAssertTrue(fetched?.data.isEmpty == true, "Streamed download should not retain file bytes in memory")
        let cachedURL = try XCTUnwrap(fetched?.cached?.url)
        XCTAssertEqual(try Data(contentsOf: cachedURL), file)
        XCTAssertEqual(transport.requests.map(\.method), Array(repeating: "gram.get_file_chunk", count: 3))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }
}
