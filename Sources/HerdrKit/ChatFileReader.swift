import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
#if canImport(os)
import os
#endif

/// Safety and resource limits enforced when reading and rendering untrusted chat files.
public struct ChatFileLimits: Equatable, Sendable {
    /// Server-side `fs.read_range` per-request clamp (1 MiB, `SPEC-step2.md` §1).
    public static let maxRangeChunkBytes = 1 * 1024 * 1024
    /// Default chunk size for sequential range reads (1 MiB minimizes round trips on large PDFs/sheets).
    public static let defaultChunkBytes = 1 * 1024 * 1024
    /// Prefix cap for bounded delimited-table (CSV/TSV) previews so multi-megabyte tables render
    /// immediately without downloading the whole file into memory.
    public static let defaultCSVPreviewBytes = 2 * 1024 * 1024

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
    public let maxTableCellChars: Int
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
        maxTableCellChars: Int = 4_096,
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
        self.maxTableCellChars = maxTableCellChars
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
    case connectionLost
    case notFound
    case permissionDenied
    case secretFileNotAllowed
    case tooLarge(limitBytes: Int, actualBytes: UInt64?)
    case fileChanged
    case corrupted(String)
    case unsupportedOnLegacyHost(ChatFileKind)
    case cancelled
    case readFailed(String)

    public static let defaultConnectionLostMessage = "Connection lost. Check your connection and try again."
    public static let defaultNotFoundMessage = "This file could not be found on the host."
    public static let defaultPermissionDeniedMessage = "You do not have permission to open this file."
    public static let defaultSecretNotAllowedMessage = "Sensitive or secret files cannot be opened."
    public static let defaultCorruptedMessage = "This file is damaged and cannot be opened."
    public static let defaultReadFailedMessage = "Could not read this file right now. Try again."

    public var errorDescription: String? {
        switch self {
        case .connectionLost:
            return Self.defaultConnectionLostMessage
        case .notFound:
            return Self.defaultNotFoundMessage
        case .permissionDenied:
            return Self.defaultPermissionDeniedMessage
        case .secretFileNotAllowed:
            return Self.defaultSecretNotAllowedMessage
        case .tooLarge(let limitBytes, _):
            return "This file is larger than the \(ChatPreviewFooter.formatBytes(limitBytes)) preview limit."
        case .fileChanged:
            return "This file changed while it was being read."
        case .corrupted(let reason):
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || Self.isTechnicalErrorText(trimmed) {
                return Self.defaultCorruptedMessage
            }
            return trimmed
        case .unsupportedOnLegacyHost(let kind):
            return "Update herdr on this host to preview \(kind.displayLabel.lowercased()) files."
        case .cancelled:
            return "File loading was cancelled."
        case .readFailed(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || Self.isTechnicalErrorText(trimmed) {
                return Self.defaultReadFailedMessage
            }
            return trimmed
        }
    }

    /// Whether the user can still try saving or sharing this file from the error state.
    public var allowsExport: Bool {
        switch self {
        case .notFound, .permissionDenied, .secretFileNotAllowed:
            return false
        default:
            return true
        }
    }

    /// Whether the user can still try saving the file or reloading it.
    public var canReload: Bool {
        switch self {
        case .connectionLost, .fileChanged, .readFailed, .cancelled:
            return true
        default:
            return false
        }
    }

    /// Maps any transport, OS, API, or parser error into a plain-language `ChatFileLoadError`.
    /// Technical details are never placed in the user-facing sentence; callers should log `error` separately.
    public static func from(_ error: Error, limitBytes: Int = ChatFileLimits.default.maxDownloadBytes) -> ChatFileLoadError {
        if let loadErr = error as? ChatFileLoadError {
            switch loadErr {
            case .readFailed(let detail) where Self.isTechnicalErrorText(detail):
                return Self.classifyTechnicalText(detail)
            case .corrupted(let reason) where Self.isTechnicalErrorText(reason):
                return .corrupted("")
            default:
                return loadErr
            }
        }
        if error is CancellationError {
            return .cancelled
        }
        if let apiErr = error as? APIError {
            return ChatFileReader.mapAPIError(apiErr, limitBytes: limitBytes)
        }
        if let fileErr = error as? ChatFileError {
            return ChatFileReader.mapChatFileError(fileErr)
        }
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .cancelled:
                return .cancelled
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                 .internationalRoamingOff, .dataNotAllowed, .callIsActive:
                return .connectionLost
            default:
                return .readFailed("")
            }
        }
        if let posixErr = error as? POSIXError {
            switch posixErr.code {
            case .ENOENT:
                return .notFound
            case .EACCES, .EPERM:
                return .permissionDenied
            case .ECONNRESET, .EPIPE, .ETIMEDOUT, .ENETDOWN, .ENETUNREACH, .ECONNREFUSED, .ENOTCONN:
                return .connectionLost
            default:
                return .readFailed("")
            }
        }
        if let cocoaErr = error as? CocoaError {
            switch cocoaErr.code {
            case .fileNoSuchFile, .fileReadNoSuchFile:
                return .notFound
            case .fileReadNoPermission, .fileWriteNoPermission:
                return .permissionDenied
            case .userCancelled:
                return .cancelled
            #if canImport(Darwin)
            case .fileReadCorruptFile, .fileReadInapplicableStringEncoding:
                return .corrupted("")
            #endif
            default:
                return .readFailed("")
            }
        }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain {
            if nsErr.code == NSURLErrorCancelled { return .cancelled }
            return .connectionLost
        }
        if nsErr.domain == NSPOSIXErrorDomain {
            switch Int32(nsErr.code) {
            case ENOENT: return .notFound
            case EACCES, EPERM: return .permissionDenied
            case ECONNRESET, EPIPE, ETIMEDOUT, ENETDOWN, ENETUNREACH, ECONNREFUSED, ENOTCONN:
                return .connectionLost
            default: break
            }
        }
        let raw = "\(nsErr.localizedDescription) \(String(describing: error))"
        return classifyTechnicalText(raw)
    }

    /// Returns one plain, user-facing sentence for any viewer/export error.
    /// Uses `fallback` when the underlying error is a generic read failure with no specific category.
    public static func plainMessage(
        for error: Error,
        fallback: String = defaultReadFailedMessage,
        limitBytes: Int = ChatFileLimits.default.maxDownloadBytes
    ) -> String {
        let mapped = from(error, limitBytes: limitBytes)
        if case .readFailed(let detail) = mapped, detail.isEmpty || isTechnicalErrorText(detail) {
            return fallback
        }
        return mapped.errorDescription ?? fallback
    }

    /// True when `text` contains technical/OS/protocol diagnostics that must stay in logs only.
    public static func isTechnicalErrorText(_ text: String) -> Bool {
        let lower = text.lowercased()
        let markers = [
            "error domain=",
            "nsurlerrordomain",
            "nscocoaerrordomain",
            "nsposixerrordomain",
            "nsosstatuserrordomain",
            "avfoundationerrordomain",
            "coremediaerrordomain",
            "webkiterrordomain",
            "archive entry \"",
            "herdr api-bridge",
            "ssh: rejected",
            "ssh:",
            "open failed",
            "no more sessions",
            "callerror:",
            "typeerror:",
            "rangeerror:",
            "syntaxerror:",
            "domexception",
            "fs_read_range_unsupported",
            "enoent",
            "eacces",
            "eperm",
            "econnreset",
            "etimedout",
            "epipe",
            "xl/",
            "word/",
            "ppt/",
            "code=-",
            "0x",
        ]
        for marker in markers {
            if lower.contains(marker) {
                return true
            }
        }
        return false
    }

    private static func classifyTechnicalText(_ raw: String) -> ChatFileLoadError {
        let lower = raw.lowercased()
        if lower.contains("not connected")
            || lower.contains("connection lost")
            || lower.contains("connection reset")
            || lower.contains("connection refused")
            || lower.contains("broken pipe")
            || lower.contains("timed out")
            || lower.contains("timeout")
            || lower.contains("offline")
            || lower.contains("ssh: rejected")
            || lower.contains("open failed")
            || lower.contains("no more sessions")
            || lower.contains("channel closed")
            || lower.contains("api-bridge")
            || lower.contains("network")
            || lower.contains("unreachable")
        {
            return .connectionLost
        }
        if lower.contains("enoent") || lower.contains("no such file") || lower.contains("not_found") {
            return .notFound
        }
        if lower.contains("eacces") || lower.contains("eperm") || lower.contains("permission denied") {
            return .permissionDenied
        }
        return .readFailed("")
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
            let result = try await client.fsStatFile(path: path, target: agent.paneID)
            try ChatFileReader.verifyResolvedStat(result, cwd: agent.cwd)
            return result
        } catch let error as ChatFileLoadError {
            throw error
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

/// Parsed prefix preview of a delimited table (CSV/TSV), bounded so large tables (e.g. 23 MB CSV)
/// show rows immediately without loading the entire file into memory.
public struct ChatFileTablePreview: Equatable, Sendable {
    public let document: ChatTableDocument
    public let previewText: String
    public let totalBytes: UInt64
    public let truncatedBySize: Bool

    public init(
        document: ChatTableDocument,
        previewText: String,
        totalBytes: UInt64,
        truncatedBySize: Bool
    ) {
        self.document = document
        self.previewText = previewText
        self.totalBytes = totalBytes
        self.truncatedBySize = truncatedBySize
    }
}

/// Reads chat files using `fs.stat_file` + `fs.read_range` when supported, or falls back to
/// today's `fs.read_file` / SSH reader with today's size limits on older hosts.
public enum ChatFileReader {
    #if canImport(os)
    private static let log = Logger(subsystem: "herdrup", category: "chat-file-reader")
    #endif

    private static func logTechnicalError(_ context: String, _ error: Error) {
        #if canImport(os)
        log.warning("\(context, privacy: .public): \(String(describing: error), privacy: .public)")
        #endif
    }

    /// Refuses a resolved path returned by `fs.stat_file` when its real target is a secret,
    /// hidden, traversal, or blocked system path (even if the requested path was a benign symlink).
    public static func verifyResolvedStat(_ stat: FileStatResult, cwd: String?) throws {
        let resolved = stat.path.trimmingCharacters(in: .whitespacesAndNewlines)
        if !resolved.isEmpty && ChatFilePolicy.isBlockedChatFilePath(resolved, cwd: cwd) {
            throw ChatFileLoadError.secretFileNotAllowed
        }
    }

    /// Reads the entire file into memory within `limits`, reporting optional progress `[0, 1]`.
    /// Set `validate: false` when downloading raw bytes for Save/Share so broken or oversized-for-preview
    /// files can still be exported (`SPEC-step2.md` §5).
    public static func readAll(
        file: ChatFile,
        source: any ChatFileRangeSource,
        limits: ChatFileLimits = .default,
        chunkSize: Int = ChatFileLimits.defaultChunkBytes,
        validate: Bool = true,
        cwd: String? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> ChatFileLoadedBytes {
        try Task.checkCancellation()
        if ChatFilePolicy.isBlockedChatFilePath(file.path, cwd: cwd) {
            throw ChatFileLoadError.secretFileNotAllowed
        }

        if await source.supportsRangeRead {
            return try await readAllViaRanges(
                file: file,
                source: source,
                limits: limits,
                chunkSize: chunkSize,
                validate: validate,
                cwd: cwd,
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
            if validate {
                try validateBytes(data, kind: file.kind, path: file.path, mime: file.mime, limits: limits)
            }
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
            logTechnicalError("readAll.legacy", error)
            throw ChatFileLoadError.from(error, limitBytes: ChatFileLimits.legacyLimit(for: file.kind))
        }
    }

    private static func readAllViaRanges(
        file: ChatFile,
        source: any ChatFileRangeSource,
        limits: ChatFileLimits,
        chunkSize: Int,
        validate: Bool,
        cwd: String?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> ChatFileLoadedBytes {
        let stat: FileStatResult
        do {
            stat = try await source.stat(path: file.path)
        } catch let error as ChatFileLoadError {
            throw error
        } catch let error as APIError {
            let cap = validate ? limits.maxPreviewBytes(for: file.kind, path: file.path, mime: file.mime) : limits.maxDownloadBytes
            throw mapAPIError(error, limitBytes: cap)
        } catch is CancellationError {
            throw ChatFileLoadError.cancelled
        } catch {
            logTechnicalError("readAllViaRanges.stat", error)
            let cap = validate ? limits.maxPreviewBytes(for: file.kind, path: file.path, mime: file.mime) : limits.maxDownloadBytes
            throw ChatFileLoadError.from(error, limitBytes: cap)
        }
        try verifyResolvedStat(stat, cwd: cwd)

        let effectiveMime = stat.mime.isEmpty ? file.mime : stat.mime
        let maxBytes = validate
            ? limits.maxPreviewBytes(for: file.kind, path: file.path, mime: effectiveMime)
            : limits.maxDownloadBytes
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
                logTechnicalError("readAllViaRanges.readRange", error)
                throw ChatFileLoadError.from(error, limitBytes: maxBytes)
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

        if validate {
            try validateBytes(buffer, kind: file.kind, path: file.path, mime: effectiveMime, limits: limits)
        }
        onProgress?(1.0)
        return ChatFileLoadedBytes(
            data: buffer,
            mime: effectiveMime,
            size: UInt64(buffer.count),
            version: stat.version,
            usedRangeAPI: true
        )
    }

    /// Reads at most `maxPreviewBytes` of a delimited table (CSV/TSV) via `fs.read_range` and parses
    /// it off the main thread so large tables (e.g. 23 MB CSV) display rows immediately without
    /// downloading the whole file or hitting `maxSheetBytes`.
    public static func readTablePreview(
        file: ChatFile,
        source: any ChatFileRangeSource,
        limits: ChatFileLimits = .default,
        maxPreviewBytes: Int = ChatFileLimits.defaultCSVPreviewBytes,
        cwd: String? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> ChatFileTablePreview {
        try Task.checkCancellation()
        if ChatFilePolicy.isBlockedChatFilePath(file.path, cwd: cwd) {
            throw ChatFileLoadError.secretFileNotAllowed
        }

        let previewCap = max(64 * 1024, min(maxPreviewBytes, limits.maxSheetBytes))

        if await source.supportsRangeRead {
            let stat: FileStatResult
            do {
                stat = try await source.stat(path: file.path)
            } catch let error as ChatFileLoadError {
                throw error
            } catch let error as APIError {
                throw mapAPIError(error, limitBytes: limits.maxDownloadBytes)
            } catch is CancellationError {
                throw ChatFileLoadError.cancelled
            } catch {
                logTechnicalError("readTablePreview.stat", error)
                throw ChatFileLoadError.from(error, limitBytes: limits.maxDownloadBytes)
            }
            try verifyResolvedStat(stat, cwd: cwd)

            let targetBytes = Int(min(stat.size, UInt64(previewCap)))
            let truncatedBySize = stat.size > UInt64(targetBytes)
            var buffer = Data()
            buffer.reserveCapacity(targetBytes)
            var offset: UInt64 = 0
            let chunkCap = ChatFileLimits.maxRangeChunkBytes

            while buffer.count < targetBytes {
                try Task.checkCancellation()
                let want = min(chunkCap, targetBytes - buffer.count)
                let piece: FileRangeResult
                do {
                    piece = try await source.readRange(
                        path: file.path,
                        offset: offset,
                        length: want,
                        version: stat.version
                    )
                } catch let error as ChatFileLoadError {
                    throw error
                } catch let error as APIError {
                    throw mapAPIError(error, limitBytes: limits.maxDownloadBytes)
                } catch is CancellationError {
                    throw ChatFileLoadError.cancelled
                } catch {
                    logTechnicalError("readTablePreview.readRange", error)
                    throw ChatFileLoadError.from(error, limitBytes: limits.maxDownloadBytes)
                }

                if !piece.version.isEmpty && piece.version != stat.version {
                    throw ChatFileLoadError.fileChanged
                }
                guard let chunk = piece.data else {
                    throw ChatFileLoadError.corrupted("The host returned malformed file data.")
                }
                let allowed = min(chunk.count, targetBytes - buffer.count)
                if allowed > 0 {
                    buffer.append(chunk.prefix(allowed))
                    offset += UInt64(allowed)
                }
                if targetBytes > 0 {
                    onProgress?(min(1.0, Double(buffer.count) / Double(targetBytes)))
                }
                if piece.eof || chunk.isEmpty || buffer.count >= targetBytes {
                    break
                }
            }

            let parseSlice = truncatedBySize ? trimTrailingPartialLine(buffer) : buffer
            var doc = try ChatTableParser.parseDelimited(data: parseSlice, filename: file.filename, limits: limits)
            if truncatedBySize {
                let rowCount = doc.sheets.first?.rows.count ?? 0
                let totalLabel = ChatPreviewFooter.formatBytes(Int(clamping: stat.size))
                let note = "Showing the first \(rowCount) rows of \(totalLabel). Save to view the full file."
                doc = ChatTableDocument(sheets: doc.sheets, truncated: true, truncationNote: note)
            }
            let previewText = String(decoding: parseSlice, as: UTF8.self)
            onProgress?(1.0)
            return ChatFileTablePreview(
                document: doc,
                previewText: previewText,
                totalBytes: stat.size,
                truncatedBySize: truncatedBySize
            )
        }

        // Legacy fallback without `fs_read_range`.
        let loaded = try await readAll(file: file, source: source, limits: limits, validate: true, cwd: cwd, onProgress: onProgress)
        let doc = try ChatTableParser.parseDelimited(data: loaded.data, filename: file.filename, limits: limits)
        return ChatFileTablePreview(
            document: doc,
            previewText: String(decoding: loaded.data, as: UTF8.self),
            totalBytes: loaded.size,
            truncatedBySize: false
        )
    }

    /// Streams a file directly to `destinationURL` on disk via `fs.read_range` without accumulating
    /// the entire file (e.g. a 36 MB PDF) in a heap `Data` buffer.
    public static func streamToFile(
        file: ChatFile,
        source: any ChatFileRangeSource,
        destinationURL: URL,
        limits: ChatFileLimits = .default,
        chunkSize: Int = ChatFileLimits.defaultChunkBytes,
        validate: Bool = true,
        cwd: String? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> (mime: String, size: UInt64, version: String?) {
        try Task.checkCancellation()
        if ChatFilePolicy.isBlockedChatFilePath(file.path, cwd: cwd) {
            throw ChatFileLoadError.secretFileNotAllowed
        }

        let stat: FileStatResult
        do {
            stat = try await source.stat(path: file.path)
        } catch let error as ChatFileLoadError {
            throw error
        } catch let error as APIError {
            let cap = validate ? limits.maxPreviewBytes(for: file.kind, path: file.path, mime: file.mime) : limits.maxDownloadBytes
            throw mapAPIError(error, limitBytes: cap)
        } catch is CancellationError {
            throw ChatFileLoadError.cancelled
        } catch {
            logTechnicalError("streamToFile.stat", error)
            let cap = validate ? limits.maxPreviewBytes(for: file.kind, path: file.path, mime: file.mime) : limits.maxDownloadBytes
            throw ChatFileLoadError.from(error, limitBytes: cap)
        }
        try verifyResolvedStat(stat, cwd: cwd)

        let effectiveMime = stat.mime.isEmpty ? file.mime : stat.mime
        let maxBytes = validate
            ? limits.maxPreviewBytes(for: file.kind, path: file.path, mime: effectiveMime)
            : limits.maxDownloadBytes
        guard stat.size <= UInt64(maxBytes) else {
            throw ChatFileLoadError.tooLarge(limitBytes: maxBytes, actualBytes: stat.size)
        }

        let fm = FileManager.default
        if !fm.createFile(atPath: destinationURL.path, contents: nil) {
            throw ChatFileLoadError.readFailed("Could not create temporary file.")
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: destinationURL)
        } catch {
            try? fm.removeItem(at: destinationURL)
            logTechnicalError("streamToFile.openTemp", error)
            throw ChatFileLoadError.from(error)
        }

        var succeeded = false
        defer {
            try? handle.close()
            if !succeeded {
                try? fm.removeItem(at: destinationURL)
            }
        }

        if stat.size == 0 {
            succeeded = true
            onProgress?(1.0)
            return (effectiveMime, 0, stat.version)
        }

        let clampedChunk = max(1, min(chunkSize, ChatFileLimits.maxRangeChunkBytes))
        var offset: UInt64 = 0
        var checkedHeader = false

        while true {
            try Task.checkCancellation()
            let remaining = UInt64(maxBytes) - offset
            let want = Int(min(UInt64(clampedChunk), remaining + 1))
            let piece: FileRangeResult
            do {
                piece = try await source.readRange(
                    path: file.path,
                    offset: offset,
                    length: min(clampedChunk, max(1, want)),
                    version: stat.version
                )
            } catch let error as ChatFileLoadError {
                throw error
            } catch let error as APIError {
                throw mapAPIError(error, limitBytes: maxBytes)
            } catch is CancellationError {
                throw ChatFileLoadError.cancelled
            } catch {
                logTechnicalError("streamToFile.readRange", error)
                throw ChatFileLoadError.from(error, limitBytes: maxBytes)
            }

            if !piece.version.isEmpty && piece.version != stat.version {
                throw ChatFileLoadError.fileChanged
            }
            guard let chunk = piece.data else {
                throw ChatFileLoadError.corrupted("The host returned malformed file data.")
            }
            if offset + UInt64(chunk.count) > UInt64(maxBytes) {
                throw ChatFileLoadError.tooLarge(limitBytes: maxBytes, actualBytes: piece.size)
            }

            // Fail fast on the first chunk for non-PDF files rather than downloading 36 MB first.
            if validate && !checkedHeader && !chunk.isEmpty {
                checkedHeader = true
                if file.kind == .pdf {
                    let header = Data("%PDF-".utf8)
                    guard chunk.prefix(1024).range(of: header) != nil else {
                        throw ChatFileLoadError.corrupted("This file is not a valid PDF.")
                    }
                }
            }

            if !chunk.isEmpty {
                do {
                    try handle.write(contentsOf: chunk)
                } catch {
                    logTechnicalError("streamToFile.writeTemp", error)
                    throw ChatFileLoadError.from(error)
                }
                offset += UInt64(chunk.count)
            }

            if stat.size > 0 {
                onProgress?(min(1.0, Double(offset) / Double(stat.size)))
            }
            if piece.eof || chunk.isEmpty || offset >= stat.size {
                break
            }
        }

        succeeded = true
        onProgress?(1.0)
        return (effectiveMime, offset, stat.version)
    }

    private static func trimTrailingPartialLine(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        if let lastNL = data.lastIndex(of: 0x0A) {
            return data.prefix(upTo: data.index(after: lastNL))
        }
        if let lastCR = data.lastIndex(of: 0x0D) {
            return data.prefix(upTo: data.index(after: lastCR))
        }
        return data
    }

    /// Reads one bounded byte range (used by `AVAssetResourceLoaderDelegate` for audio/video streaming).
    public static func readWindow(
        path: String,
        source: any ChatFileRangeSource,
        offset: UInt64,
        length: Int,
        version: String?,
        cwd: String? = nil
    ) async throws -> FileRangeResult {
        try Task.checkCancellation()
        if ChatFilePolicy.isBlockedChatFilePath(path, cwd: cwd) {
            throw ChatFileLoadError.secretFileNotAllowed
        }
        let clamped = max(0, min(length, ChatFileLimits.maxRangeChunkBytes))
        do {
            let boundVersion: String?
            if let existing = version, !existing.isEmpty {
                boundVersion = existing
            } else {
                let stat = try await source.stat(path: path)
                try verifyResolvedStat(stat, cwd: cwd)
                boundVersion = stat.version.isEmpty ? nil : stat.version
            }
            let result = try await source.readRange(
                path: path,
                offset: offset,
                length: clamped,
                version: boundVersion
            )
            if let expected = boundVersion, !expected.isEmpty, !result.version.isEmpty, result.version != expected {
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
            logTechnicalError("readWindow", error)
            throw ChatFileLoadError.from(error, limitBytes: ChatFileLimits.default.maxDownloadBytes)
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
            if ChatFileKind.isDelimitedTable(path: path, mime: mime) {
                if data.contains(0) {
                    throw ChatFileLoadError.corrupted("This table file contains binary data and could not be opened.")
                }
            } else {
                try validateZipIfApplicable(data, path: path, limits: limits)
            }
        case .document, .slides:
            try validateZipIfApplicable(data, path: path, limits: limits)
        case .audio, .video, .archive, .other:
            break
        }
    }

    private static let zipBasedOfficeExtensions: Set<String> = [
        "xlsx", "xlsm", "xltx",
        "docx", "docm", "dotx",
        "pptx", "pptm", "potx",
        "ods", "odt", "odp",
    ]

    private static func validateZipIfApplicable(_ data: Data, path: String, limits: ChatFileLimits) throws {
        let ext = ChatFileKind.fileExtension(for: path)
        let hasZipSignature = data.count >= 4 &&
            data[data.startIndex] == 0x50 &&
            data[data.startIndex + 1] == 0x4B &&
            (
                (data[data.startIndex + 2] == 0x03 && data[data.startIndex + 3] == 0x04) ||
                (data[data.startIndex + 2] == 0x05 && data[data.startIndex + 3] == 0x06) ||
                (data[data.startIndex + 2] == 0x07 && data[data.startIndex + 3] == 0x08)
            )
        if zipBasedOfficeExtensions.contains(ext) || hasZipSignature {
            try validateZipArchive(data, limits: limits)
        }
    }

    /// Validates a ZIP/OOXML archive's End-of-Central-Directory, Central Directory, and Local File
    /// Headers without inflating any compressed payload. Rejects zip bombs (entry count or unpacked
    /// byte caps, including EOCD count lies and ZIP64 records) and `..` / absolute entry paths.
    public static func validateZipArchive(_ data: Data, limits: ChatFileLimits = .default) throws {
        try data.withUnsafeBytes { rawBuf in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            let n = bytes.count
            guard n >= 22 else {
                throw ChatFileLoadError.corrupted("This document archive is damaged and could not be opened.")
            }

            func readU16(_ offset: Int) -> UInt16 {
                UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
            }
            func readU32(_ offset: Int) -> UInt32 {
                UInt32(bytes[offset])
                    | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16)
                    | (UInt32(bytes[offset + 3]) << 24)
            }
            func readU64(_ offset: Int) -> UInt64 {
                UInt64(readU32(offset)) | (UInt64(readU32(offset + 4)) << 32)
            }

            // 1. Locate End of Central Directory (0x06054b50), searching backwards within max comment window.
            let minEOCD = max(0, n - 22 - 65_535)
            var eocdOffset: Int?
            var pos = n - 22
            while pos >= minEOCD {
                if bytes[pos] == 0x50 && bytes[pos + 1] == 0x4B && bytes[pos + 2] == 0x05 && bytes[pos + 3] == 0x06 {
                    let commentLen = Int(readU16(pos + 20))
                    if pos + 22 + commentLen == n {
                        eocdOffset = pos
                        break
                    }
                }
                if pos == 0 { break }
                pos -= 1
            }
            guard let eocd = eocdOffset else {
                throw ChatFileLoadError.corrupted("This document archive is damaged and could not be opened.")
            }

            var declaredEntries = UInt64(readU16(eocd + 10))
            var cdSize = UInt64(readU32(eocd + 12))
            var cdOffset = UInt64(readU32(eocd + 16))

            // Handle ZIP64 EOCD if sentinel values are used or a ZIP64 locator precedes EOCD.
            let needsZip64 = (declaredEntries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF)
            if eocd >= 20, readU32(eocd - 20) == 0x0706_4B50 {
                let z64Offset64 = readU64(eocd - 12)
                guard z64Offset64 <= UInt64(eocd - 20),
                      let z64Offset = Int(exactly: z64Offset64),
                      z64Offset + 56 <= eocd - 20,
                      readU32(z64Offset) == 0x0606_4B50
                else {
                    throw ChatFileLoadError.corrupted("This document archive has an invalid ZIP64 directory.")
                }
                declaredEntries = readU64(z64Offset + 32)
                cdSize = readU64(z64Offset + 40)
                cdOffset = readU64(z64Offset + 48)
            } else if needsZip64 {
                throw ChatFileLoadError.corrupted("This document archive is missing its ZIP64 directory.")
            }

            if declaredEntries > UInt64(limits.maxZipEntries) {
                throw ChatFileLoadError.corrupted("This document archive has too many entries to preview safely.")
            }
            guard cdOffset <= UInt64(eocd),
                  cdSize <= UInt64(eocd) - cdOffset,
                  let cdStart = Int(exactly: cdOffset),
                  let cdLength = Int(exactly: cdSize)
            else {
                throw ChatFileLoadError.corrupted("This document archive directory is out of bounds.")
            }

            let cdEnd = cdStart + cdLength
            var cursor = cdStart
            var actualEntries = 0
            var totalUnpacked: UInt64 = 0

            // 2. Walk every Central Directory entry (never trusting declaredEntries alone).
            while cursor < cdEnd {
                guard cursor + 46 <= cdEnd, readU32(cursor) == 0x0201_4B50 else {
                    throw ChatFileLoadError.corrupted("This document archive directory is damaged.")
                }
                actualEntries += 1
                if actualEntries > limits.maxZipEntries {
                    throw ChatFileLoadError.corrupted("This document archive has too many entries to preview safely.")
                }

                let compressedSize32 = readU32(cursor + 20)
                let uncompressedSize32 = readU32(cursor + 24)
                let nameLen = Int(readU16(cursor + 28))
                let extraLen = Int(readU16(cursor + 30))
                let commentLen = Int(readU16(cursor + 32))
                let localOffset32 = readU32(cursor + 42)

                let nameStart = cursor + 46
                let extraStart = nameStart + nameLen
                let nextCursor = extraStart + extraLen + commentLen
                guard nextCursor <= cdEnd else {
                    throw ChatFileLoadError.corrupted("This document archive entry is truncated.")
                }

                // Validate entry name against path traversal and control characters.
                let nameSlice = bytes[nameStart..<(nameStart + nameLen)]
                if nameSlice.contains(0) {
                    throw ChatFileLoadError.corrupted("This document archive contains an invalid entry name.")
                }
                let entryName = String(decoding: nameSlice, as: UTF8.self)
                if entryName.hasPrefix("/") || entryName.hasPrefix("\\") || entryName.contains("\\")
                    || ChatFilePolicy.hasControlOrBidiChars(entryName)
                    || ChatFilePolicy.isWindowsDrivePath(entryName)
                    || entryName.split(separator: "/", omittingEmptySubsequences: false).contains("..")
                {
                    throw ChatFileLoadError.corrupted("This document archive contains an unsafe entry path.")
                }

                var uncompressedSize = UInt64(uncompressedSize32)
                var localOffset = UInt64(localOffset32)
                if uncompressedSize32 == 0xFFFF_FFFF || compressedSize32 == 0xFFFF_FFFF || localOffset32 == 0xFFFF_FFFF {
                    // Parse ZIP64 Extended Information Extra Field (0x0001).
                    var extraPos = extraStart
                    let extraEnd = extraStart + extraLen
                    var foundZip64Extra = false
                    while extraPos + 4 <= extraEnd {
                        let headerID = readU16(extraPos)
                        let dataSize = Int(readU16(extraPos + 2))
                        let fieldStart = extraPos + 4
                        let fieldEnd = fieldStart + dataSize
                        guard fieldEnd <= extraEnd else { break }
                        if headerID == 0x0001 {
                            var off = fieldStart
                            if uncompressedSize32 == 0xFFFF_FFFF {
                                guard off + 8 <= fieldEnd else {
                                    throw ChatFileLoadError.corrupted("This document archive has a truncated ZIP64 entry.")
                                }
                                uncompressedSize = readU64(off)
                                off += 8
                            }
                            if compressedSize32 == 0xFFFF_FFFF {
                                guard off + 8 <= fieldEnd else {
                                    throw ChatFileLoadError.corrupted("This document archive has a truncated ZIP64 entry.")
                                }
                                off += 8
                            }
                            if localOffset32 == 0xFFFF_FFFF {
                                guard off + 8 <= fieldEnd else {
                                    throw ChatFileLoadError.corrupted("This document archive has a truncated ZIP64 entry.")
                                }
                                localOffset = readU64(off)
                            }
                            foundZip64Extra = true
                            break
                        }
                        extraPos = fieldEnd
                    }
                    if !foundZip64Extra {
                        throw ChatFileLoadError.corrupted("This document archive is missing ZIP64 size metadata.")
                    }
                }

                // Cross-check Local File Header declared uncompressed size if present in bounds.
                if let lfhOffset = Int(exactly: localOffset),
                   lfhOffset >= 0,
                   lfhOffset + 30 <= cdStart,
                   readU32(lfhOffset) == 0x0403_4B50
                {
                    let lfhUncompressed32 = readU32(lfhOffset + 22)
                    if lfhUncompressed32 != 0xFFFF_FFFF {
                        uncompressedSize = max(uncompressedSize, UInt64(lfhUncompressed32))
                    }
                }

                let (nextTotal, overflow) = totalUnpacked.addingReportingOverflow(uncompressedSize)
                if overflow || nextTotal > UInt64(limits.maxZipUnpackedBytes) {
                    throw ChatFileLoadError.tooLarge(
                        limitBytes: limits.maxZipUnpackedBytes,
                        actualBytes: overflow ? nil : nextTotal
                    )
                }
                totalUnpacked = nextTotal
                cursor = nextCursor
            }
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
            logTechnicalError("mapAPIError(\(error.code))", error)
            return .readFailed("")
        }
    }

    public static func mapChatFileError(_ error: ChatFileError) -> ChatFileLoadError {
        switch error {
        case .notFound:
            return .notFound
        case .permissionDenied, .unavailableForGuest, .unavailableForPeer:
            return .permissionDenied
        case .secretFileNotAllowed, .hiddenFileNotAllowed, .blockedSystemPath, .symlinkNotAllowed:
            return .secretFileNotAllowed
        case .tooLarge(let limit):
            return .tooLarge(limitBytes: limit, actualBytes: nil)
        case .fileChanged:
            return .fileChanged
        case .timedOut:
            return .connectionLost
        case .binaryTextFile, .invalidImageContent:
            return .corrupted(error.description)
        case .cancelled:
            return .cancelled
        case .remoteReadFailed:
            logTechnicalError("mapChatFileError.remoteReadFailed", error)
            return .readFailed("")
        default:
            return .readFailed(error.description)
        }
    }
}
