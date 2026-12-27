import Foundation

/// Safety and resource limits enforced when reading and rendering untrusted chat files.
public struct ChatFileLimits: Equatable, Sendable {
    /// Server-side `fs.read_range` per-request clamp (1 MiB, `SPEC-step2.md` §1).
    public static let maxRangeChunkBytes = 1 * 1024 * 1024
    /// Default chunk size for sequential range reads (512 KiB balances round-trips and memory).
    public static let defaultChunkBytes = 512 * 1024

    public let maxTextBytes: Int
    public let maxImageBytes: Int
    public let maxSVGBytes: Int
    public let maxPDFBytes: Int
    public let maxOfficeBytes: Int
    public let maxSheetBytes: Int
    public let maxDownloadBytes: Int
    public let maxPDFPages: Int
    public let maxTableRows: Int
    public let maxTableColumns: Int
    public let maxTableCells: Int
    public let maxZipEntries: Int
    public let maxZipUnpackedBytes: Int

    public init(
        maxTextBytes: Int = 5 * 1024 * 1024,
        maxImageBytes: Int = 25 * 1024 * 1024,
        maxSVGBytes: Int = SVGDiagram.maxBytes,
        maxPDFBytes: Int = 50 * 1024 * 1024,
        maxOfficeBytes: Int = 50 * 1024 * 1024,
        maxSheetBytes: Int = 15 * 1024 * 1024,
        maxDownloadBytes: Int = 100 * 1024 * 1024,
        maxPDFPages: Int = 2_000,
        maxTableRows: Int = 50_000,
        maxTableColumns: Int = 256,
        maxTableCells: Int = 250_000,
        maxZipEntries: Int = 2_000,
        maxZipUnpackedBytes: Int = 64 * 1024 * 1024
    ) {
        self.maxTextBytes = maxTextBytes
        self.maxImageBytes = maxImageBytes
        self.maxSVGBytes = maxSVGBytes
        self.maxPDFBytes = maxPDFBytes
        self.maxOfficeBytes = maxOfficeBytes
        self.maxSheetBytes = maxSheetBytes
        self.maxDownloadBytes = maxDownloadBytes
        self.maxPDFPages = maxPDFPages
        self.maxTableRows = maxTableRows
        self.maxTableColumns = maxTableColumns
        self.maxTableCells = maxTableCells
        self.maxZipEntries = maxZipEntries
        self.maxZipUnpackedBytes = maxZipUnpackedBytes
    }

    public static let `default` = ChatFileLimits()

    /// Maximum bytes allowed when reading a full file over `fs.read_range` for inline preview.
    public func maxPreviewBytes(for kind: ChatFileKind, path: String, mime: String? = nil) -> Int {
        switch kind {
        case .pdf:
            return maxPDFBytes
        case .image:
            return ChatFileKind.isSVG(path: path, mime: mime) ? maxSVGBytes : maxImageBytes
        case .sheet:
            return ChatFileKind.isDelimitedTable(path: path, mime: mime) ? maxSheetBytes : maxOfficeBytes
        case .document, .slides:
            return maxOfficeBytes
        case .page, .text:
            return maxTextBytes
        case .audio, .video:
            return maxDownloadBytes
        case .archive, .other:
            return maxDownloadBytes
        }
    }

    /// Legacy host limits (hosts without `fs_read_range` keep today's exact `ChatFilePolicy` caps).
    public static func legacyLimit(for kind: ChatFileKind) -> Int {
        switch kind {
        case .image:
            return ChatFilePolicy.maxImageBytes
        default:
            return ChatFilePolicy.maxTextBytes
        }
    }
}

/// Plain-language errors surfaced by `ChatFileReader` and `ChatFileViewer`.
/// Every case produces one short, user-facing sentence suitable for the viewer's error state.
public enum ChatFileLoadError: Error, LocalizedError, Equatable, Sendable {
    case notFound
    case permissionDenied
    case tooLarge(limitBytes: Int, actualBytes: UInt64?)
    case fileChanged
    case corrupted(String)
    case unsupportedOnLegacyHost(ChatFileKind)
    case cancelled
    case readFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notFound:
            return "This file could not be found on the host."
        case .permissionDenied:
            return "You do not have permission to open this file."
        case .tooLarge(let limitBytes, _):
            return "This file is larger than the \(ChatPreviewFooter.formatBytes(limitBytes)) preview limit."
        case .fileChanged:
            return "This file changed while it was being read."
        case .corrupted(let reason):
            return reason.isEmpty ? "This file is damaged and could not be opened." : reason
        case .unsupportedOnLegacyHost(let kind):
            return "Update herdr on this host to preview \(kind.displayLabel.lowercased()) files."
        case .cancelled:
            return "File loading was cancelled."
        case .readFailed(let detail):
            return detail.isEmpty ? "This file could not be read from the host." : detail
        }
    }

    /// Whether the user can still try saving the file or reloading it.
    public var canReload: Bool {
        switch self {
        case .fileChanged, .readFailed, .cancelled:
            return true
        default:
            return false
        }
    }
}

/// Transport abstraction for reading chat files (supports both `fs.read_range` and legacy fallback).
public protocol ChatFileRangeSource: Sendable {
    /// True when the connected host advertises `fs_read_range`.
    var supportsRangeRead: Bool { get async }
    func stat(path: String) async throws -> FileStatResult
    func readRange(path: String, offset: UInt64, length: Int, version: String?) async throws -> FileRangeResult
    func readLegacy(path: String) async throws -> Data
}

/// Live `ChatFileRangeSource` backed by `HerdrClient` and an `AgentInfo`.
public struct HerdrClientChatFileSource: ChatFileRangeSource {
    public let client: HerdrClient
    public let agent: AgentInfo

    public init(client: HerdrClient, agent: AgentInfo) {
        self.client = client
        self.agent = agent
    }

    public var supportsRangeRead: Bool {
        get async {
            let caps = try? await client.knownCapabilities()
            return caps?.fsReadRange == true
        }
    }

    public func stat(path: String) async throws -> FileStatResult {
        do {
            return try await client.fsStatFile(path: path, target: agent.paneID)
        } catch let error as APIError {
            throw ChatFileReader.mapAPIError(error, limitBytes: ChatFileLimits.default.maxDownloadBytes)
        }
    }

    public func readRange(
        path: String,
        offset: UInt64,
        length: Int,
        version: String?
    ) async throws -> FileRangeResult {
        do {
            return try await client.fsReadRange(
                path: path,
                target: agent.paneID,
                offset: offset,
                length: length,
                version: version
            )
        } catch let error as APIError {
            throw ChatFileReader.mapAPIError(error, limitBytes: ChatFileLimits.default.maxDownloadBytes)
        }
    }

    public func readLegacy(path: String) async throws -> Data {
        do {
            return try await client.chatFile(path: path, agent: agent)
        } catch let error as ChatFileError {
            throw ChatFileReader.mapChatFileError(error)
        }
    }
}

/// Loaded file payload + metadata returned by `ChatFileReader.readAll`.
public struct ChatFileLoadedBytes: Equatable, Sendable {
    public let data: Data
    public let mime: String
    public let size: UInt64
    public let version: String?
    public let usedRangeAPI: Bool

    public init(data: Data, mime: String, size: UInt64, version: String?, usedRangeAPI: Bool) {
        self.data = data
        self.mime = mime
        self.size = size
        self.version = version
        self.usedRangeAPI = usedRangeAPI
    }
}

/// Reads chat files using `fs.stat_file` + `fs.read_range` when supported, or falls back to
/// today's `fs.read_file` / SSH reader with today's size limits on older hosts.
public enum ChatFileReader {
    /// Reads the entire file into memory within `limits`, reporting optional progress `[0, 1]`.
    public static func readAll(
        file: ChatFile,
        source: any ChatFileRangeSource,
        limits: ChatFileLimits = .default,
        chunkSize: Int = ChatFileLimits.defaultChunkBytes,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> ChatFileLoadedBytes {
        try Task.checkCancellation()

        if await source.supportsRangeRead {
            return try await readAllViaRanges(
                file: file,
                source: source,
                limits: limits,
                chunkSize: chunkSize,
                onProgress: onProgress
            )
        }

        // Legacy fallback: hosts without `fs_read_range` keep today's exact size limits & allowlist.
        do {
            let data = try await source.readLegacy(path: file.path)
            let legacyCap = ChatFileLimits.legacyLimit(for: file.kind)
            guard data.count <= legacyCap else {
                throw ChatFileLoadError.tooLarge(limitBytes: legacyCap, actualBytes: UInt64(data.count))
            }
            try validateBytes(data, kind: file.kind, path: file.path, mime: file.mime, limits: limits)
            onProgress?(1.0)
            return ChatFileLoadedBytes(
                data: data,
                mime: file.mime,
                size: UInt64(data.count),
                version: nil,
                usedRangeAPI: false
            )
        } catch let error as ChatFileLoadError {
            throw error
        } catch let error as ChatFileError {
            if error == .unsupportedFileType {
                throw ChatFileLoadError.unsupportedOnLegacyHost(file.kind)
            }
            throw mapChatFileError(error)
        } catch is CancellationError {
            throw ChatFileLoadError.cancelled
        } catch {
            throw ChatFileLoadError.readFailed(error.localizedDescription)
        }
    }

    private static func readAllViaRanges(
        file: ChatFile,
        source: any ChatFileRangeSource,
        limits: ChatFileLimits,
        chunkSize: Int,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> ChatFileLoadedBytes {
        let stat: FileStatResult
        do {
            stat = try await source.stat(path: file.path)
        } catch let error as ChatFileLoadError {
            throw error
        } catch let error as APIError {
            throw mapAPIError(error, limitBytes: limits.maxPreviewBytes(for: file.kind, path: file.path, mime: file.mime))
        } catch is CancellationError {
            throw ChatFileLoadError.cancelled
        } catch {
            throw ChatFileLoadError.readFailed(error.localizedDescription)
        }

        let effectiveMime = stat.mime.isEmpty ? file.mime : stat.mime
        let maxBytes = limits.maxPreviewBytes(for: file.kind, path: file.path, mime: effectiveMime)
        guard stat.size <= UInt64(maxBytes) else {
            throw ChatFileLoadError.tooLarge(limitBytes: maxBytes, actualBytes: stat.size)
        }

        if stat.size == 0 {
            onProgress?(1.0)
            return ChatFileLoadedBytes(
                data: Data(),
                mime: effectiveMime,
                size: 0,
                version: stat.version,
                usedRangeAPI: true
            )
        }

        let clampedChunk = max(1, min(chunkSize, ChatFileLimits.maxRangeChunkBytes))
        var buffer = Data()
        buffer.reserveCapacity(Int(min(stat.size, UInt64(maxBytes))))
        var offset: UInt64 = 0

        while true {
            try Task.checkCancellation()
            let remaining = Int(min(UInt64(clampedChunk), UInt64(maxBytes) - UInt64(buffer.count) + 1))
            let piece: FileRangeResult
            do {
                piece = try await source.readRange(
                    path: file.path,
                    offset: offset,
                    length: min(clampedChunk, remaining),
                    version: stat.version
                )
            } catch let error as ChatFileLoadError {
                throw error
            } catch let error as APIError {
                throw mapAPIError(error, limitBytes: maxBytes)
            } catch is CancellationError {
                throw ChatFileLoadError.cancelled
            } catch {
                throw ChatFileLoadError.readFailed(error.localizedDescription)
            }

            if !piece.version.isEmpty && piece.version != stat.version {
                throw ChatFileLoadError.fileChanged
            }
            guard let chunk = piece.data else {
                throw ChatFileLoadError.corrupted("The host returned malformed file data.")
            }
            if buffer.count + chunk.count > maxBytes {
                throw ChatFileLoadError.tooLarge(limitBytes: maxBytes, actualBytes: piece.size)
            }
            buffer.append(chunk)
            offset += UInt64(chunk.count)

            if stat.size > 0 {
                onProgress?(min(1.0, Double(offset) / Double(stat.size)))
            }
            if piece.eof || chunk.isEmpty || offset >= stat.size {
                break
            }
        }

        try validateBytes(buffer, kind: file.kind, path: file.path, mime: effectiveMime, limits: limits)
        onProgress?(1.0)
        return ChatFileLoadedBytes(
            data: buffer,
            mime: effectiveMime,
            size: UInt64(buffer.count),
            version: stat.version,
            usedRangeAPI: true
        )
    }

    /// Reads one bounded byte range (used by `AVAssetResourceLoaderDelegate` for audio/video streaming).
    public static func readWindow(
        path: String,
        source: any ChatFileRangeSource,
        offset: UInt64,
        length: Int,
        version: String?
    ) async throws -> FileRangeResult {
        try Task.checkCancellation()
        let clamped = max(0, min(length, ChatFileLimits.maxRangeChunkBytes))
        do {
            let result = try await source.readRange(
                path: path,
                offset: offset,
                length: clamped,
                version: version
            )
            if let expected = version, !expected.isEmpty, !result.version.isEmpty, result.version != expected {
                throw ChatFileLoadError.fileChanged
            }
            guard result.data != nil else {
                throw ChatFileLoadError.corrupted("The host returned malformed media bytes.")
            }
            return result
        } catch let error as ChatFileLoadError {
            throw error
        } catch let error as APIError {
            throw mapAPIError(error, limitBytes: ChatFileLimits.default.maxDownloadBytes)
        } catch is CancellationError {
            throw ChatFileLoadError.cancelled
        } catch {
            throw ChatFileLoadError.readFailed(error.localizedDescription)
        }
    }

    /// Lightweight structural validation of untrusted bytes before handing them to a viewer.
    public static func validateBytes(
        _ data: Data,
        kind: ChatFileKind,
        path: String,
        mime: String,
        limits: ChatFileLimits = .default
    ) throws {
        if data.isEmpty { return }
        switch kind {
        case .pdf:
            let header = Data("%PDF-".utf8)
            // PDF spec allows up to 1024 leading bytes before %PDF- header.
            let prefix = data.prefix(1024)
            guard prefix.range(of: header) != nil else {
                throw ChatFileLoadError.corrupted("This file is not a valid PDF.")
            }
        case .image:
            if ChatFileKind.isSVG(path: path, mime: mime) {
                guard data.count <= limits.maxSVGBytes else {
                    throw ChatFileLoadError.tooLarge(limitBytes: limits.maxSVGBytes, actualBytes: UInt64(data.count))
                }
                if data.contains(0) {
                    throw ChatFileLoadError.corrupted("This SVG file contains binary data and could not be opened.")
                }
                let text = String(decoding: data, as: UTF8.self)
                guard SVGDiagram.sanitize(text) != nil else {
                    throw ChatFileLoadError.corrupted("This SVG file is malformed and could not be rendered safely.")
                }
            } else {
                try validateRasterImageHeader(data, mime: mime, ext: ChatFileKind.fileExtension(for: path))
            }
        case .text, .page:
            if data.contains(0) {
                throw ChatFileLoadError.corrupted("This file contains binary data and cannot be shown as text.")
            }
        case .sheet:
            if ChatFileKind.isDelimitedTable(path: path, mime: mime), data.contains(0) {
                throw ChatFileLoadError.corrupted("This table file contains binary data and could not be opened.")
            }
        case .document, .slides, .audio, .video, .archive, .other:
            break
        }
    }

    private static func validateRasterImageHeader(_ data: Data, mime: String, ext: String) throws {
        let bytes = [UInt8](data.prefix(12))
        let lowerMime = mime.lowercased()
        if lowerMime == "image/png" || ext == "png" {
            let sig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            guard bytes.count >= 8, Array(bytes[0..<8]) == sig else {
                throw ChatFileLoadError.corrupted("This PNG image is damaged and could not be opened.")
            }
        } else if lowerMime == "image/jpeg" || ext == "jpg" || ext == "jpeg" {
            guard bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF else {
                throw ChatFileLoadError.corrupted("This JPEG image is damaged and could not be opened.")
            }
        } else if lowerMime == "image/gif" || ext == "gif" {
            let g87: [UInt8] = Array("GIF87a".utf8)
            let g89: [UInt8] = Array("GIF89a".utf8)
            guard bytes.count >= 6, Array(bytes[0..<6]) == g87 || Array(bytes[0..<6]) == g89 else {
                throw ChatFileLoadError.corrupted("This GIF image is damaged and could not be opened.")
            }
        } else if lowerMime == "image/webp" || ext == "webp" {
            let riff: [UInt8] = Array("RIFF".utf8)
            let webp: [UInt8] = Array("WEBP".utf8)
            guard bytes.count >= 12, Array(bytes[0..<4]) == riff, Array(bytes[8..<12]) == webp else {
                throw ChatFileLoadError.corrupted("This WebP image is damaged and could not be opened.")
            }
        }
    }

    public static func mapAPIError(_ error: APIError, limitBytes: Int) -> ChatFileLoadError {
        switch error.code {
        case "not_found":
            return .notFound
        case "guest_forbidden", "permission_denied":
            return .permissionDenied
        case "file_too_large":
            return .tooLarge(limitBytes: limitBytes, actualBytes: nil)
        case "file_changed":
            return .fileChanged
        case "not_a_file", "invalid_params":
            return .corrupted("This path is not a readable file.")
        default:
            return .readFailed(error.message)
        }
    }

    public static func mapChatFileError(_ error: ChatFileError) -> ChatFileLoadError {
        switch error {
        case .notFound:
            return .notFound
        case .permissionDenied, .unavailableForGuest, .unavailableForPeer,
             .secretFileNotAllowed, .hiddenFileNotAllowed, .blockedSystemPath:
            return .permissionDenied
        case .tooLarge(let limit):
            return .tooLarge(limitBytes: limit, actualBytes: nil)
        case .fileChanged:
            return .fileChanged
        case .binaryTextFile, .invalidImageContent:
            return .corrupted(error.description)
        case .cancelled:
            return .cancelled
        default:
            return .readFailed(error.description)
        }
    }
}
