import Foundation

/// Lookup key scoping an inline reply image reference to one connection and conversation
/// (`(connection, target, topic, subagent, review, path)`), so two machines or agents that
/// happen to reference `/tmp/shot.png` never collide.
public struct TranscriptImageLookupKey: Hashable, Sendable {
    public let connection: String
    public let target: String
    public let topic: String?
    public let subagent: String?
    public let review: String?
    public let path: String

    public init(
        connection: String,
        target: String,
        topic: String? = nil,
        subagent: String? = nil,
        review: String? = nil,
        path: String
    ) {
        self.connection = connection
        self.target = target
        self.topic = topic
        self.subagent = subagent
        self.review = review
        self.path = path
    }
}

/// Metadata + payload for a cached inline preview thumbnail.
public struct CachedTranscriptImageThumbnail: Equatable, Sendable {
    public let name: String
    public let mime: String
    public let size: UInt64
    public let sha256: String
    public let width: UInt32
    public let height: UInt32
    public let data: Data
    /// True when the inline preview came from a full-resolution download fallback
    /// (e.g. GIF/WebP `thumbnail_unavailable`).
    public let isFullFallback: Bool

    public init(
        name: String,
        mime: String,
        size: UInt64,
        sha256: String,
        width: UInt32,
        height: UInt32,
        data: Data,
        isFullFallback: Bool = false
    ) {
        self.name = name
        self.mime = mime
        self.size = size
        self.sha256 = sha256
        self.width = width
        self.height = height
        self.data = data
        self.isFullFallback = isFullFallback
    }
}

/// A full-resolution inline reply image kept on disk under its verified `sha256`, ready for
/// QuickLook without copying to a temp file.
public struct CachedTranscriptImageFile: Equatable, Sendable {
    public let url: URL
    public let name: String
    public let mime: String
    public let size: Int
    public let sha256: String

    public init(url: URL, name: String, mime: String, size: Int, sha256: String) {
        self.url = url
        self.name = name
        self.mime = mime
        self.size = size
        self.sha256 = sha256
    }
}

/// Thread-safe, bounded two-tier cache for inline reply images:
///
/// 1. **In-memory bounded LRU** mapping `(connection, target, topic, subagent, review, path)`
///    to `sha256` and storing decoded preview thumbnail bytes by `sha256`. Eliminates repeat
///    RPCs while scrolling or switching between Chat and Terminal.
/// 2. **On-disk bounded LRU** keyed by verified content `sha256` under `<root>/full/<sha256>/`
///    (payload-first, `meta.json`-last, `.completeFileProtection` on Darwin), so tapping a
///    previously opened image opens QuickLook immediately without re-downloading chunks.
///
/// An epoch counter prevents in-flight downloads from refilling the cache after sign-out or
/// `UITestReset` calls `invalidate()`. Lives in `HerdrKit` so Linux CI exercises every lookup,
/// integrity gate, eviction order, and invalidation path.
public final class TranscriptImageCache: @unchecked Sendable {
    public static let defaultMaxThumbnailBytes = 24 * 1024 * 1024
    public static let defaultMaxThumbnailEntries = 128
    public static let defaultMaxLookupEntries = 512
    public static let defaultMaxFullBytes = 128 * 1024 * 1024

    private static let fullDirName = "full"
    private static let payloadDirName = "payload"
    private static let metaFileName = "meta.json"

    private struct DiskMeta: Codable {
        let sha256: String
        let name: String
        let mime: String
        let size: Int
    }

    private struct ThumbnailBox {
        let entry: CachedTranscriptImageThumbnail
        var touchedSeq: UInt64
    }

    private struct LookupBox {
        let sha256: String
        var touchedSeq: UInt64
    }

    public let root: URL
    public let maxThumbnailBytes: Int
    public let maxThumbnailEntries: Int
    public let maxLookupEntries: Int
    public let maxFullBytes: Int

    private let lock = NSLock()
    private var epoch: Int = 0
    private var sequence: UInt64 = 0
    private var lookupToSHA: [TranscriptImageLookupKey: LookupBox] = [:]
    private var thumbnailsBySHA: [String: ThumbnailBox] = [:]
    private var thumbnailBytesTotal: Int = 0

    public init(
        root: URL,
        maxThumbnailBytes: Int = defaultMaxThumbnailBytes,
        maxThumbnailEntries: Int = defaultMaxThumbnailEntries,
        maxLookupEntries: Int = defaultMaxLookupEntries,
        maxFullBytes: Int = defaultMaxFullBytes
    ) {
        self.root = root
        self.maxThumbnailBytes = max(1, maxThumbnailBytes)
        self.maxThumbnailEntries = max(1, maxThumbnailEntries)
        self.maxLookupEntries = max(1, maxLookupEntries)
        self.maxFullBytes = max(1, maxFullBytes)
    }

    /// Monotonic invalidation epoch. Capture before an async fetch and pass to `store*` so
    /// a write from before `invalidate()` is dropped.
    public var currentEpoch: Int {
        lock.withLock { epoch }
    }

    /// Looks up a cached preview thumbnail for `key`, touching both the lookup mapping and
    /// the content entry for LRU ordering.
    public func cachedThumbnail(for key: TranscriptImageLookupKey) -> CachedTranscriptImageThumbnail? {
        lock.withLock {
            guard var mapping = lookupToSHA[key],
                  var box = thumbnailsBySHA[mapping.sha256]
            else { return nil }
            sequence &+= 1
            mapping.touchedSeq = sequence
            box.touchedSeq = sequence
            lookupToSHA[key] = mapping
            thumbnailsBySHA[mapping.sha256] = box
            return box.entry
        }
    }

    /// Looks up a cached thumbnail directly by content `sha256`.
    public func cachedThumbnail(sha256: String) -> CachedTranscriptImageThumbnail? {
        guard let normalized = TranscriptImageDigest.normalizedSHA256(sha256) else { return nil }
        return lock.withLock {
            guard var box = thumbnailsBySHA[normalized] else { return nil }
            sequence &+= 1
            box.touchedSeq = sequence
            thumbnailsBySHA[normalized] = box
            return box.entry
        }
    }

    /// The `sha256` last observed for `key`, if still in the lookup index.
    public func knownSHA256(for key: TranscriptImageLookupKey) -> String? {
        lock.withLock {
            guard var mapping = lookupToSHA[key] else { return nil }
            sequence &+= 1
            mapping.touchedSeq = sequence
            lookupToSHA[key] = mapping
            return mapping.sha256
        }
    }

    /// Stores a thumbnail in memory under both `key` and its content `sha256`, evicting LRU
    /// entries when over budget. Ignored if `storeEpoch` no longer matches `currentEpoch`.
    public func storeThumbnail(
        _ entry: CachedTranscriptImageThumbnail,
        for key: TranscriptImageLookupKey,
        epoch storeEpoch: Int? = nil
    ) {
        guard !entry.data.isEmpty,
              let sha = TranscriptImageDigest.normalizedSHA256(entry.sha256)
        else { return }
        lock.withLock {
            if let storeEpoch, storeEpoch != epoch { return }
            sequence &+= 1
            lookupToSHA[key] = LookupBox(sha256: sha, touchedSeq: sequence)
            trimLookupLocked()

            guard entry.data.count <= maxThumbnailBytes else { return }
            let normalizedEntry = CachedTranscriptImageThumbnail(
                name: entry.name,
                mime: entry.mime,
                size: entry.size,
                sha256: sha,
                width: entry.width,
                height: entry.height,
                data: entry.data,
                isFullFallback: entry.isFullFallback
            )
            if let old = thumbnailsBySHA[sha] {
                thumbnailBytesTotal -= old.entry.data.count
            }
            thumbnailsBySHA[sha] = ThumbnailBox(entry: normalizedEntry, touchedSeq: sequence)
            thumbnailBytesTotal += normalizedEntry.data.count
            evictThumbnailsLocked()
        }
    }

    /// Looks up a cached full-resolution image on disk by `key` (via its recorded `sha256`).
    public func cachedFullFile(for key: TranscriptImageLookupKey) -> CachedTranscriptImageFile? {
        guard let sha = knownSHA256(for: key) else { return nil }
        return cachedFullFile(sha256: sha)
    }

    /// Looks up a cached full-resolution image on disk by content `sha256`.
    /// Verifies metadata and file size match before returning; touches directory mtime for LRU.
    public func cachedFullFile(sha256: String) -> CachedTranscriptImageFile? {
        guard let sha = TranscriptImageDigest.normalizedSHA256(sha256) else { return nil }
        let dir = fullEntryDirectory(forSHA256: sha)
        guard let metaData = try? Data(contentsOf: dir.appendingPathComponent(Self.metaFileName)),
              let meta = try? JSONDecoder().decode(DiskMeta.self, from: metaData),
              meta.sha256 == sha
        else { return nil }

        let url = dir.appendingPathComponent(Self.payloadDirName, isDirectory: true)
            .appendingPathComponent(meta.name)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size == meta.size, size > 0
        else { return nil }

        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
        return CachedTranscriptImageFile(
            url: url,
            name: meta.name,
            mime: meta.mime,
            size: size,
            sha256: sha
        )
    }

    /// Stores verified full-resolution image bytes on disk keyed by `image.sha256` and links
    /// `key` to that digest. Returns nil if the bytes fail SHA-256 verification, exceed
    /// `maxFullBytes`, the epoch changed, or disk I/O fails.
    @discardableResult
    public func storeFullImage(
        _ image: TranscriptImageData,
        for key: TranscriptImageLookupKey? = nil,
        epoch storeEpoch: Int? = nil
    ) -> CachedTranscriptImageFile? {
        guard !image.data.isEmpty,
              image.data.count <= maxFullBytes,
              let sha = TranscriptImageDigest.normalizedSHA256(image.sha256),
              TranscriptImageDigest.sha256Hex(image.data) == sha
        else { return nil }

        if let storeEpoch, currentEpoch != storeEpoch { return nil }

        let dir = fullEntryDirectory(forSHA256: sha)
        let safeName = GramStaging.safeFileName(image.name)
        do {
            try? FileManager.default.removeItem(at: dir)
            let payloadDir = dir.appendingPathComponent(Self.payloadDirName, isDirectory: true)
            try FileManager.default.createDirectory(at: payloadDir, withIntermediateDirectories: true)
            let url = payloadDir.appendingPathComponent(safeName)
            try image.data.write(to: url, options: [.atomic])
            Self.protect(url)
            let meta = DiskMeta(sha256: sha, name: safeName, mime: image.mime, size: image.data.count)
            try JSONEncoder().encode(meta).write(
                to: dir.appendingPathComponent(Self.metaFileName),
                options: [.atomic]
            )
            if let storeEpoch, currentEpoch != storeEpoch {
                try? FileManager.default.removeItem(at: dir)
                return nil
            }
            if let key {
                lock.withLock {
                    if let storeEpoch, storeEpoch != epoch { return }
                    sequence &+= 1
                    lookupToSHA[key] = LookupBox(sha256: sha, touchedSeq: sequence)
                    trimLookupLocked()
                }
            }
            evictFullFiles()
            return CachedTranscriptImageFile(
                url: url,
                name: safeName,
                mime: image.mime,
                size: image.data.count,
                sha256: sha
            )
        } catch {
            try? FileManager.default.removeItem(at: dir)
            return nil
        }
    }

    /// True when `url` lives inside this cache's `root` directory, so `GramPreviewRouter.discard`
    /// never deletes a cached full-resolution file when QuickLook closes. Compared by path
    /// components so a sibling directory with a shared prefix is never matched.
    public func containsCachedURL(_ url: URL) -> Bool {
        let rootParts = root.standardizedFileURL.pathComponents
        let urlParts = url.standardizedFileURL.pathComponents
        guard urlParts.count > rootParts.count else { return false }
        return Array(urlParts.prefix(rootParts.count)) == rootParts
    }

    /// Total bytes currently held on disk across cached full-resolution images.
    public func totalFullBytes() -> Int {
        fullDiskEntries().reduce(0) { $0 + $1.size }
    }

    /// Total bytes currently held in memory across cached thumbnails.
    public var totalThumbnailBytes: Int {
        lock.withLock { thumbnailBytesTotal }
    }

    /// Bumps the invalidation epoch, clears all in-memory thumbnails/mappings, and removes the
    /// on-disk cache root. Called on sign-out, account removal, and `UITestReset`.
    public func invalidate() {
        lock.withLock {
            epoch += 1
            lookupToSHA.removeAll()
            thumbnailsBySHA.removeAll()
            thumbnailBytesTotal = 0
        }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Internals

    private var fullRoot: URL {
        root.appendingPathComponent(Self.fullDirName, isDirectory: true)
    }

    public func fullEntryDirectory(forSHA256 sha256: String) -> URL {
        fullRoot.appendingPathComponent(sha256, isDirectory: true)
    }

    private func trimLookupLocked() {
        guard lookupToSHA.count > maxLookupEntries else { return }
        let sorted = lookupToSHA.sorted { $0.value.touchedSeq < $1.value.touchedSeq }
        let toDrop = lookupToSHA.count - maxLookupEntries
        for (k, _) in sorted.prefix(toDrop) {
            lookupToSHA.removeValue(forKey: k)
        }
    }

    private func evictThumbnailsLocked() {
        guard thumbnailBytesTotal > maxThumbnailBytes || thumbnailsBySHA.count > maxThumbnailEntries else {
            return
        }
        let sorted = thumbnailsBySHA.sorted { $0.value.touchedSeq < $1.value.touchedSeq }
        for (sha, box) in sorted {
            guard thumbnailBytesTotal > maxThumbnailBytes || thumbnailsBySHA.count > maxThumbnailEntries else {
                break
            }
            thumbnailsBySHA.removeValue(forKey: sha)
            thumbnailBytesTotal -= box.entry.data.count
        }
    }

    private struct DiskEntry {
        let dir: URL
        let size: Int
        let touched: Date
    }

    private func fullDiskEntries() -> [DiskEntry] {
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: fullRoot,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return [] }
        return dirs.compactMap { dir in
            let touched = (try? dir.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            return DiskEntry(dir: dir, size: diskPayloadBytes(in: dir), touched: touched)
        }
    }

    private func diskPayloadBytes(in dir: URL) -> Int {
        if let data = try? Data(contentsOf: dir.appendingPathComponent(Self.metaFileName)),
           let meta = try? JSONDecoder().decode(DiskMeta.self, from: data)
        {
            return meta.size
        }
        let payload = dir.appendingPathComponent(Self.payloadDirName, isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: payload,
            includingPropertiesForKeys: [.fileSizeKey]
        )) ?? []
        return files.reduce(0) {
            $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    private func evictFullFiles() {
        var all = fullDiskEntries()
        var total = all.reduce(0) { $0 + $1.size }
        guard total > maxFullBytes else { return }
        all.sort { $0.touched < $1.touched }
        for entry in all {
            guard total > maxFullBytes else { break }
            try? FileManager.default.removeItem(at: entry.dir)
            total -= entry.size
        }
    }

    private static func protect(_ url: URL) {
        #if canImport(Darwin)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: url.path
        )
        #endif
    }
}
