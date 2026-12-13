import Crypto
import Foundation
import XCTest
@testable import HerdrKit

final class TranscriptImageTests: XCTestCase {
    private static let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03, 0x04])
    private static let gifBytes = Data("GIF89a\u{01}\u{00}\u{01}\u{00}\u{00}\u{00}\u{00};".utf8)

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static let pongWithImages =
        #"{"id":"x","result":{"type":"pong","version":"0.9.5","protocol":23,"capabilities":{"agent_transcript":true,"transcript_images":true}}}"#
    private static let pongWithoutImages =
        #"{"id":"x","result":{"type":"pong","version":"0.9.4","protocol":22,"capabilities":{"agent_transcript":true}}}"#

    private final class GuestRecordingTransport: HerdrTransport, @unchecked Sendable {
        let actsAsGuest = true
        private let inner: RecordingTransport

        init(answer: @escaping RecordingTransport.Answer) {
            self.inner = RecordingTransport(answer: answer)
        }

        var requests: [(method: String, params: [String: Any])] { inner.requests }

        func roundTrip(_ requestLine: String) async throws -> String {
            try await inner.roundTrip(requestLine)
        }

        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
            inner.stream(requestLine)
        }
    }

    // MARK: - ServerCapabilities.transcriptImages

    func testServerCapabilitiesDecodesTranscriptImagesLeniently() throws {
        let on = try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{"transcript_images":true}"#.utf8))
        XCTAssertTrue(on.transcriptImages)

        let off = try JSONDecoder().decode(ServerCapabilities.self, from: Data(#"{"transcript_images":false}"#.utf8))
        XCTAssertFalse(off.transcriptImages)

        let legacy = try JSONDecoder().decode(ServerCapabilities.self, from: Data("{}".utf8))
        XCTAssertFalse(legacy.transcriptImages)
    }

    // MARK: - Thumbnail RPC (owner & guest, params, busy retry, error mapping, validation)

    func testTranscriptImageThumbnailEncodesParamsAndDecodesResult() async throws {
        let sourceSHA = Self.sha256(Self.pngBytes)
        let thumbBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x11, 0x22, 0x33])
        let transport = RecordingTransport { method, _ in
            if method == "ping" { return Self.pongWithImages }
            return Self.encodeResult([
                "type": "transcript_image_thumbnail",
                "name": "shot.png",
                "mime": "image/png",
                "size": Self.pngBytes.count,
                "sha256": sourceSHA.uppercased(),
                "width": 640,
                "height": 480,
                "thumbnail_size": thumbBytes.count,
                "data_base64": thumbBytes.base64EncodedString(),
            ])
        }
        let client = HerdrClient(transport: transport)
        let supported = await client.advertisesTranscriptImages()
        XCTAssertTrue(supported)

        let thumb = try await client.transcriptImageThumbnail(
            target: "w1:p1",
            path: "/tmp/shot.png",
            topic: "topic-7",
            maxPx: 4096 // must clamp to 1024
        )
        XCTAssertEqual(thumb.name, "shot.png")
        XCTAssertEqual(thumb.mime, "image/png")
        XCTAssertEqual(thumb.size, UInt64(Self.pngBytes.count))
        XCTAssertEqual(thumb.sha256, sourceSHA)
        XCTAssertEqual(thumb.width, 640)
        XCTAssertEqual(thumb.height, 480)
        XCTAssertEqual(thumb.data, thumbBytes)

        let last = try transport.last()
        XCTAssertEqual(last.method, "agent.transcript.image")
        XCTAssertEqual(last.params["target"] as? String, "w1:p1")
        XCTAssertEqual(last.params["path"] as? String, "/tmp/shot.png")
        XCTAssertEqual(last.params["topic"] as? String, "topic-7")
        XCTAssertNil(last.params["subagent"])
        XCTAssertNil(last.params["review"])
        XCTAssertNil(last.params["offset"])
        let thumbParam = try XCTUnwrap(last.params["thumbnail"] as? [String: Any])
        XCTAssertEqual(thumbParam["max_px"] as? Int, 1024)
    }

    func testTranscriptImageWorksOnGuestConnection() async throws {
        let sourceSHA = Self.sha256(Self.pngBytes)
        let thumbBytes = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let guestTransport = GuestRecordingTransport { method, _ in
            if method == "ping" { return Self.pongWithImages }
            return Self.encodeResult([
                "type": "transcript_image_thumbnail",
                "name": "guest-shot.png",
                "mime": "image/png",
                "size": Self.pngBytes.count,
                "sha256": sourceSHA,
                "width": 120,
                "height": 80,
                "thumbnail_size": thumbBytes.count,
                "data_base64": thumbBytes.base64EncodedString(),
            ])
        }
        let client = HerdrClient(transport: guestTransport)
        let supported = await client.advertisesTranscriptImages()
        XCTAssertTrue(supported)
        let thumb = try await client.transcriptImageThumbnail(target: "llm-opt", path: "/tmp/guest-shot.png")
        XCTAssertEqual(thumb.name, "guest-shot.png")
        XCTAssertEqual(thumb.data, thumbBytes)
    }

    func testTranscriptImageRefusedWhenCapabilityAbsent() async {
        let transport = RecordingTransport(reply: Self.pongWithoutImages)
        let client = HerdrClient(transport: transport)
        do {
            _ = try await client.transcriptImageThumbnail(target: "w1:p1", path: "/tmp/a.png")
            XCTFail("expected unsupported")
        } catch let error as TranscriptImageError {
            XCTAssertEqual(error, .unsupported)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        // Only `ping` was sent; `agent.transcript.image` was never sent to the legacy daemon.
        XCTAssertEqual(transport.requests.map(\.method), ["ping"])
    }

    func testTranscriptImageRetriesBusyWithBackoffThenSucceeds() async throws {
        let sourceSHA = Self.sha256(Self.pngBytes)
        let thumbBytes = Data([0xFF, 0xD8, 0xFF, 0xAA])
        let lock = NSLock()
        var imageCalls = 0
        let transport = RecordingTransport { method, _ in
            if method == "ping" { return Self.pongWithImages }
            let attempt = lock.withLock { () -> Int in
                imageCalls += 1
                return imageCalls
            }
            if attempt <= 2 {
                return RecordingTransport.errorReply(code: "busy", message: "thumbnail queue full")
            }
            return Self.encodeResult([
                "type": "transcript_image_thumbnail",
                "name": "busy.png",
                "mime": "image/png",
                "size": Self.pngBytes.count,
                "sha256": sourceSHA,
                "width": 100,
                "height": 100,
                "thumbnail_size": thumbBytes.count,
                "data_base64": thumbBytes.base64EncodedString(),
            ])
        }
        let client = HerdrClient(transport: transport)
        let thumb = try await client.transcriptImageThumbnail(
            target: "w1:p1",
            path: "/tmp/busy.png",
            busyRetryDelaysNs: [0, 0]
        )
        XCTAssertEqual(thumb.name, "busy.png")
        XCTAssertEqual(imageCalls, 3)
    }

    func testTranscriptImageErrorCodeMapping() async {
        let cases: [(String, TranscriptImageError)] = [
            ("thumbnail_unavailable", .thumbnailUnavailable),
            ("busy", .busy),
            ("not_found", .notFound),
            ("invalid_image", .invalidImage),
            ("image_too_large", .imageTooLarge),
            ("image_not_referenced", .notReferenced),
            ("transcript_images_unsupported", .unsupported),
        ]
        for (code, expected) in cases {
            let transport = RecordingTransport { method, _ in
                if method == "ping" { return Self.pongWithImages }
                return RecordingTransport.errorReply(code: code, message: "err \(code)")
            }
            let client = HerdrClient(transport: transport)
            do {
                _ = try await client.transcriptImageThumbnail(
                    target: "w1:p1",
                    path: "/tmp/x.png",
                    busyRetryDelaysNs: []
                )
                XCTFail("expected \(expected) for \(code)")
            } catch let error as TranscriptImageError {
                XCTAssertEqual(error, expected, "code=\(code)")
            } catch {
                XCTFail("unexpected error for \(code): \(error)")
            }
        }
    }

    // MARK: - Chunked download, SHA-256 verification, and thumbnail_unavailable fallback

    func testTranscriptImageDownloadAssemblesMultipleChunksAndVerifiesSHA256() async throws {
        // 1.2 MiB synthetic payload -> 3 chunks (512 KiB + 512 KiB + 200 KiB).
        let totalBytes = 512 * 1024 * 2 + 200 * 1024
        var payload = Data(count: totalBytes)
        for i in 0..<totalBytes {
            payload[i] = UInt8((i &* 31 &+ 7) & 0xFF)
        }
        let digest = Self.sha256(payload)
        let lock = NSLock()
        var chunk2BusyOnce = false

        let transport = RecordingTransport { method, params in
            if method == "ping" { return Self.pongWithImages }
            let offset = params["offset"] as? Int ?? 0
            if offset == 512 * 1024 {
                let shouldBusy = lock.withLock { () -> Bool in
                    if !chunk2BusyOnce {
                        chunk2BusyOnce = true
                        return true
                    }
                    return false
                }
                if shouldBusy {
                    return RecordingTransport.errorReply(code: "busy", message: "try again")
                }
            }
            let end = min(offset + HerdrClient.transcriptImageMaxChunkBytes, totalBytes)
            let slice = payload[offset..<end]
            return Self.encodeResult([
                "type": "transcript_image_chunk",
                "name": "big.png",
                "mime": "image/png",
                "size": totalBytes,
                "sha256": digest,
                "offset": offset,
                "data_base64": slice.base64EncodedString(),
            ])
        }

        final class ProgressBox: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [(Int, Int)] = []
            func append(_ pair: (Int, Int)) { lock.withLock { values.append(pair) } }
            var snapshot: [(Int, Int)] { lock.withLock { values } }
        }
        let progressBox = ProgressBox()
        let client = HerdrClient(transport: transport)
        let downloaded = try await client.transcriptImageDownload(
            target: "w1:p1",
            path: "/tmp/big.png",
            busyRetryDelaysNs: [0],
            onProgress: { received, total in
                progressBox.append((received, total))
            }
        )
        XCTAssertEqual(downloaded.name, "big.png")
        XCTAssertEqual(downloaded.mime, "image/png")
        XCTAssertEqual(downloaded.size, UInt64(totalBytes))
        XCTAssertEqual(downloaded.sha256, digest)
        XCTAssertEqual(downloaded.data, payload)
        let progressMarks = progressBox.snapshot
        XCTAssertEqual(progressMarks.map(\.0), [512 * 1024, 1024 * 1024, totalBytes])
        XCTAssertEqual(progressMarks.map(\.1), [totalBytes, totalBytes, totalBytes])
    }

    func testTranscriptImageDownloadRejectsSHA256DriftAcrossChunksAndDigestMismatch() async {
        // 1. Mid-download sha256 change between chunk 0 and chunk 1.
        let chunkSize = HerdrClient.transcriptImageMaxChunkBytes
        let total = chunkSize + 100
        let firstChunk = Data(repeating: 0xAA, count: chunkSize)
        let secondChunk = Data(repeating: 0xBB, count: 100)
        let sha1 = Self.sha256(firstChunk + secondChunk)
        let sha2 = Self.sha256(Data(repeating: 0xCC, count: total))

        let driftTransport = RecordingTransport { method, params in
            if method == "ping" { return Self.pongWithImages }
            let offset = params["offset"] as? Int ?? 0
            let isFirst = offset == 0
            return Self.encodeResult([
                "type": "transcript_image_chunk",
                "name": "drift.png",
                "mime": "image/png",
                "size": total,
                "sha256": isFirst ? sha1 : sha2,
                "offset": offset,
                "data_base64": (isFirst ? firstChunk : secondChunk).base64EncodedString(),
            ])
        }
        do {
            _ = try await HerdrClient(transport: driftTransport)
                .transcriptImageDownload(target: "w1:p1", path: "/tmp/drift.png")
            XCTFail("expected invalidData on sha256 drift")
        } catch let error as TranscriptImageError {
            XCTAssertEqual(error, .invalidData)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        // 2. Assembled bytes do not match claimed sha256.
        let badDigestTransport = RecordingTransport { method, _ in
            if method == "ping" { return Self.pongWithImages }
            return Self.encodeResult([
                "type": "transcript_image_chunk",
                "name": "tampered.png",
                "mime": "image/png",
                "size": Self.pngBytes.count,
                "sha256": String(repeating: "0", count: 64),
                "offset": 0,
                "data_base64": Self.pngBytes.base64EncodedString(),
            ])
        }
        do {
            _ = try await HerdrClient(transport: badDigestTransport)
                .transcriptImageDownload(target: "w1:p1", path: "/tmp/tampered.png")
            XCTFail("expected invalidData on digest mismatch")
        } catch let error as TranscriptImageError {
            XCTAssertEqual(error, .invalidData)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        // 3. Size exceeding 25 MiB cap is rejected immediately.
        let oversizeTransport = RecordingTransport { method, _ in
            if method == "ping" { return Self.pongWithImages }
            return Self.encodeResult([
                "type": "transcript_image_chunk",
                "name": "huge.png",
                "mime": "image/png",
                "size": HerdrClient.transcriptImageMaxFileBytes + 1,
                "sha256": sha1,
                "offset": 0,
                "data_base64": Self.pngBytes.base64EncodedString(),
            ])
        }
        do {
            _ = try await HerdrClient(transport: oversizeTransport)
                .transcriptImageDownload(target: "w1:p1", path: "/tmp/huge.png")
            XCTFail("expected invalidData on > 25 MiB image")
        } catch let error as TranscriptImageError {
            XCTAssertEqual(error, .invalidData)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testTranscriptImagePreviewFallsBackToChunkedDownloadOnThumbnailUnavailable() async throws {
        let gifSHA = Self.sha256(Self.gifBytes)
        let transport = RecordingTransport { method, params in
            if method == "ping" { return Self.pongWithImages }
            if params["thumbnail"] != nil {
                return RecordingTransport.errorReply(code: "thumbnail_unavailable", message: "GIF has no JPEG thumbnail")
            }
            return Self.encodeResult([
                "type": "transcript_image_chunk",
                "name": "anim.gif",
                "mime": "image/gif",
                "size": Self.gifBytes.count,
                "sha256": gifSHA,
                "offset": 0,
                "data_base64": Self.gifBytes.base64EncodedString(),
            ])
        }
        let client = HerdrClient(transport: transport)
        let preview = try await client.transcriptImagePreview(target: "w1:p1", path: "/tmp/anim.gif")
        guard case .full(let full) = preview else {
            return XCTFail("expected .full fallback on thumbnail_unavailable")
        }
        XCTAssertEqual(full.name, "anim.gif")
        XCTAssertEqual(full.mime, "image/gif")
        XCTAssertEqual(full.sha256, gifSHA)
        XCTAssertEqual(full.data, Self.gifBytes)
    }

    // MARK: - Bounded TranscriptImageCache

    func testTranscriptImageCacheIsolationEvictionIntegrityAndInvalidation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("herdr-transcript-img-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = TranscriptImageCache(
            root: root,
            maxThumbnailBytes: 100,
            maxThumbnailEntries: 2,
            maxLookupEntries: 4,
            maxFullBytes: 40
        )

        let keyA = TranscriptImageLookupKey(connection: "conn-1", target: "w1:p1", replyID: "r1", path: "/tmp/shot.png")
        let keyB = TranscriptImageLookupKey(connection: "conn-2", target: "w1:p1", replyID: "r1", path: "/tmp/shot.png")

        let data1 = Data(repeating: 0x11, count: 24)
        let sha1 = Self.sha256(data1)
        let data2 = Data(repeating: 0x22, count: 24)
        let sha2 = Self.sha256(data2)

        let thumb1 = CachedTranscriptImageThumbnail(
            name: "shot.png", mime: "image/png", size: 24, sha256: sha1, width: 10, height: 10, data: data1
        )
        let thumb2 = CachedTranscriptImageThumbnail(
            name: "shot.png", mime: "image/png", size: 24, sha256: sha2, width: 10, height: 10, data: data2
        )

        // Same path on two distinct connections stay isolated.
        cache.storeThumbnail(thumb1, for: keyA)
        cache.storeThumbnail(thumb2, for: keyB)
        XCTAssertEqual(cache.cachedThumbnail(for: keyA)?.sha256, sha1)
        XCTAssertEqual(cache.cachedThumbnail(for: keyB)?.sha256, sha2)

        // Thumbnail LRU eviction: touch keyA, insert a 3rd entry -> keyB evicted.
        _ = cache.cachedThumbnail(for: keyA)
        let data3 = Data(repeating: 0x33, count: 24)
        let sha3 = Self.sha256(data3)
        let keyC = TranscriptImageLookupKey(connection: "conn-1", target: "w1:p1", replyID: "r1", path: "/tmp/other.png")
        let thumb3 = CachedTranscriptImageThumbnail(
            name: "other.png", mime: "image/png", size: 24, sha256: sha3, width: 10, height: 10, data: data3
        )
        cache.storeThumbnail(thumb3, for: keyC)
        XCTAssertEqual(cache.cachedThumbnail(for: keyA)?.sha256, sha1)
        XCTAssertEqual(cache.cachedThumbnail(for: keyC)?.sha256, sha3)
        XCTAssertNil(cache.cachedThumbnail(for: keyB), "LRU entry should be evicted when over maxThumbnailEntries")

        // Full disk cache rejects mismatched sha256.
        let badFull = TranscriptImageData(name: "bad.png", mime: "image/png", size: 24, sha256: sha2, data: data1)
        XCTAssertNil(cache.storeFullImage(badFull))

        // Full disk cache stores verified bytes, checks containsCachedURL, and evicts over maxFullBytes (40).
        let full1 = TranscriptImageData(name: "one.png", mime: "image/png", size: 24, sha256: sha1, data: data1)
        let stored1 = try XCTUnwrap(cache.storeFullImage(full1))
        XCTAssertTrue(cache.containsCachedURL(stored1.url))
        let sibling = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-evil/a.png")
        XCTAssertFalse(cache.containsCachedURL(sibling), "sibling prefix must not match containsCachedURL")

        // Truncated payload on disk must read as a miss.
        try Data([0x00]).write(to: stored1.url)
        XCTAssertNil(cache.cachedFullFile(sha256: sha1))

        // Restore valid full1 and store full2 (24 + 24 > 40) -> full1 evicted by LRU.
        _ = try XCTUnwrap(cache.storeFullImage(full1))
        let oldDate = Date(timeIntervalSinceNow: -60)
        try FileManager.default.setAttributes(
            [.modificationDate: oldDate],
            ofItemAtPath: cache.fullEntryDirectory(forSHA256: sha1).path
        )
        let full2 = TranscriptImageData(name: "two.png", mime: "image/png", size: 24, sha256: sha2, data: data2)
        _ = try XCTUnwrap(cache.storeFullImage(full2))
        XCTAssertNil(cache.cachedFullFile(sha256: sha1))
        XCTAssertNotNil(cache.cachedFullFile(sha256: sha2))

        // Epoch-safe invalidate clears memory + disk and rejects stale-epoch stores.
        let staleEpoch = cache.currentEpoch
        cache.invalidate()
        XCTAssertNotEqual(cache.currentEpoch, staleEpoch)
        XCTAssertNil(cache.cachedThumbnail(for: keyA))
        XCTAssertNil(cache.cachedFullFile(sha256: sha2))
        cache.storeThumbnail(thumb1, for: keyA, epoch: staleEpoch)
        XCTAssertNil(cache.cachedThumbnail(for: keyA))
        XCTAssertNil(cache.storeFullImage(full1, epoch: staleEpoch))
    }

    func testTranscriptImageCacheIsolatesOverwrittenPathsAcrossReplies() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("herdr-transcript-img-replies-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = TranscriptImageCache(root: root)
        let keyR1 = TranscriptImageLookupKey(connection: "conn-1", target: "w1:p1", replyID: "r1", path: "/tmp/shot.png")
        let keyR2 = TranscriptImageLookupKey(connection: "conn-1", target: "w1:p1", replyID: "r2", path: "/tmp/shot.png")

        let data1 = Data(repeating: 0x11, count: 32)
        let sha1 = Self.sha256(data1)
        let data2 = Data(repeating: 0x22, count: 32)
        let sha2 = Self.sha256(data2)

        let thumb1 = CachedTranscriptImageThumbnail(
            name: "shot.png", mime: "image/png", size: 32, sha256: sha1, width: 10, height: 10, data: data1
        )
        let thumb2 = CachedTranscriptImageThumbnail(
            name: "shot.png", mime: "image/png", size: 32, sha256: sha2, width: 10, height: 10, data: data2
        )

        // Storing sha1 for reply r1 must leave reply r2 as a cache miss.
        cache.storeThumbnail(thumb1, for: keyR1)
        XCTAssertEqual(cache.cachedThumbnail(for: keyR1)?.sha256, sha1)
        XCTAssertNil(cache.cachedThumbnail(for: keyR2))

        // Storing sha2 for reply r2 returns sha2 for r2 while keeping sha1 for r1.
        cache.storeThumbnail(thumb2, for: keyR2)
        XCTAssertEqual(cache.cachedThumbnail(for: keyR1)?.sha256, sha1)
        XCTAssertEqual(cache.cachedThumbnail(for: keyR2)?.sha256, sha2)

        // Full file cached under sha1 must never be returned when requesting sha2,
        // and storing full2 must never rebind reply r1's thumbnail mapping from sha1 to sha2.
        let full1 = TranscriptImageData(name: "shot.png", mime: "image/png", size: 32, sha256: sha1, data: data1)
        _ = try XCTUnwrap(cache.storeFullImage(full1))
        XCTAssertEqual(cache.cachedFullFile(sha256: sha1)?.sha256, sha1)
        XCTAssertNil(cache.cachedFullFile(sha256: sha2))

        let full2 = TranscriptImageData(name: "shot.png", mime: "image/png", size: 32, sha256: sha2, data: data2)
        _ = try XCTUnwrap(cache.storeFullImage(full2))
        XCTAssertEqual(cache.cachedFullFile(sha256: sha2)?.sha256, sha2)
        XCTAssertEqual(cache.cachedFullFile(sha256: sha1)?.sha256, sha1)
        XCTAssertEqual(cache.cachedThumbnail(for: keyR1)?.sha256, sha1)
        XCTAssertEqual(cache.cachedThumbnail(for: keyR2)?.sha256, sha2)
    }

    func testTranscriptImageDownloadThrowsImageChangedWhenOverwrittenAfterPreview() async {
        let v1SHA = Self.sha256(Data(repeating: 0x11, count: 16))
        let v2Data = Data(repeating: 0x22, count: 16)
        let v2SHA = Self.sha256(v2Data)
        let transport = RecordingTransport { method, _ in
            if method == "ping" { return Self.pongWithImages }
            return Self.encodeResult([
                "type": "transcript_image_chunk",
                "name": "shot.png",
                "mime": "image/png",
                "size": v2Data.count,
                "sha256": v2SHA,
                "offset": 0,
                "data_base64": v2Data.base64EncodedString(),
            ])
        }
        do {
            _ = try await HerdrClient(transport: transport).transcriptImageDownload(
                target: "w1:p1",
                path: "/tmp/shot.png",
                expectedSHA256: v1SHA
            )
            XCTFail("expected imageChanged when server file sha256 differs from preview expectedSHA256")
        } catch let error as TranscriptImageError {
            XCTAssertEqual(error, .imageChanged)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testHerdrClientConnectionIDsAreUnique() {
        let clientA = HerdrClient(transport: RecordingTransport(reply: Self.pongWithImages))
        let clientB = HerdrClient(transport: RecordingTransport(reply: Self.pongWithImages))
        XCTAssertFalse(clientA.connectionID.isEmpty)
        XCTAssertFalse(clientB.connectionID.isEmpty)
        XCTAssertNotEqual(clientA.connectionID, clientB.connectionID)
    }

    func testTranscriptImageErrorRetryability() {
        XCTAssertTrue(TranscriptImageError.busy.isRetryable)
        XCTAssertTrue(TranscriptImageError.thumbnailUnavailable.isRetryable)
        XCTAssertTrue(TranscriptImageError.invalidData.isRetryable)
        XCTAssertFalse(TranscriptImageError.unsupported.isRetryable)
        XCTAssertFalse(TranscriptImageError.notFound.isRetryable)
        XCTAssertFalse(TranscriptImageError.invalidImage.isRetryable)
        XCTAssertFalse(TranscriptImageError.imageTooLarge.isRetryable)
        XCTAssertFalse(TranscriptImageError.notReferenced.isRetryable)
        XCTAssertFalse(TranscriptImageError.imageChanged.isRetryable)
        XCTAssertFalse(TranscriptImageError.refused(APIError(code: "guest_forbidden", message: "denied")).isRetryable)
    }

    // MARK: - Helpers

    private static func encodeResult(_ result: [String: Any]) -> String {
        let obj: [String: Any] = ["id": "x", "result": result]
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return String(decoding: data, as: UTF8.self)
    }
}
