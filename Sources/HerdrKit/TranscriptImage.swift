import Crypto
import Foundation

// Wire shapes and decoded models for `agent.transcript.image` (`jerryfane/herdr#896`):
// bounded JPEG thumbnails and 512 KiB chunked full-resolution downloads of local raster
// images explicitly referenced in an assistant reply.

/// Thumbnail sizing params for `agent.transcript.image`.
public struct TranscriptImageThumbnailParams: Encodable, Equatable, Sendable {
    public let maxPx: UInt32

    enum CodingKeys: String, CodingKey {
        case maxPx = "max_px"
    }

    public init(maxPx: UInt32) {
        self.maxPx = maxPx
    }
}

/// Request params for `agent.transcript.image`. Nil fields are omitted from JSON.
public struct AgentTranscriptImageParams: Encodable, Equatable, Sendable {
    public let target: String
    public let path: String
    public let topic: String?
    public let subagent: String?
    public let review: String?
    public let thumbnail: TranscriptImageThumbnailParams?
    public let offset: UInt64?

    public init(
        target: String,
        path: String,
        topic: String? = nil,
        subagent: String? = nil,
        review: String? = nil,
        thumbnail: TranscriptImageThumbnailParams? = nil,
        offset: UInt64? = nil
    ) {
        self.target = target
        self.path = path
        self.topic = topic
        self.subagent = subagent
        self.review = review
        self.thumbnail = thumbnail
        self.offset = offset
    }
}

struct TranscriptImageThumbnailResult: Decodable {
    let type: String?
    let name: String
    let mime: String
    let size: UInt64
    let sha256: String
    let width: UInt32
    let height: UInt32
    let thumbnailSize: UInt64
    let dataBase64: String

    enum CodingKeys: String, CodingKey {
        case type, name, mime, size, sha256, width, height
        case thumbnailSize = "thumbnail_size"
        case dataBase64 = "data_base64"
    }
}

struct TranscriptImageChunkResult: Decodable {
    let type: String?
    let name: String
    let mime: String
    let size: UInt64
    let sha256: String
    let offset: UInt64
    let dataBase64: String

    enum CodingKeys: String, CodingKey {
        case type, name, mime, size, sha256, offset
        case dataBase64 = "data_base64"
    }
}

/// A JPEG preview of a local raster image referenced in an assistant reply.
/// `name`, `mime`, `size`, and `sha256` describe the source image on disk; `data` holds
/// the decoded JPEG thumbnail bytes at `width`×`height`.
public struct TranscriptImageThumbnail: Equatable, Sendable {
    public let name: String
    public let mime: String
    public let size: UInt64
    public let sha256: String
    public let width: UInt32
    public let height: UInt32
    public let data: Data

    public init(
        name: String,
        mime: String,
        size: UInt64,
        sha256: String,
        width: UInt32,
        height: UInt32,
        data: Data
    ) {
        self.name = name
        self.mime = mime
        self.size = size
        self.sha256 = sha256
        self.width = width
        self.height = height
        self.data = data
    }
}

/// Verified full-resolution bytes of a local raster image referenced in an assistant reply.
public struct TranscriptImageData: Equatable, Sendable {
    public let name: String
    public let mime: String
    public let size: UInt64
    public let sha256: String
    public let data: Data

    public init(name: String, mime: String, size: UInt64, sha256: String, data: Data) {
        self.name = name
        self.mime = mime
        self.size = size
        self.sha256 = sha256
        self.data = data
    }
}

/// The result of fetching an inline reply image preview: a rendered JPEG thumbnail, or
/// the verified full-resolution image when the server answered `thumbnail_unavailable`
/// (e.g. GIF or WebP).
public enum TranscriptImagePreview: Equatable, Sendable {
    case thumbnail(TranscriptImageThumbnail)
    case full(TranscriptImageData)

    public var name: String {
        switch self {
        case .thumbnail(let t): return t.name
        case .full(let f): return f.name
        }
    }

    public var mime: String {
        switch self {
        case .thumbnail(let t): return t.mime
        case .full(let f): return f.mime
        }
    }

    public var size: UInt64 {
        switch self {
        case .thumbnail(let t): return t.size
        case .full(let f): return f.size
        }
    }

    public var sha256: String {
        switch self {
        case .thumbnail(let t): return t.sha256
        case .full(let f): return f.sha256
        }
    }

    public var data: Data {
        switch self {
        case .thumbnail(let t): return t.data
        case .full(let f): return f.data
        }
    }
}

/// Typed failures from `agent.transcript.image`.
public enum TranscriptImageError: Error, Equatable, Sendable {
    /// Server does not advertise `transcript_images` or answered `transcript_images_unsupported`.
    case unsupported
    /// Server cannot JPEG-thumbnail this format (e.g. GIF/WebP); fall back to full download.
    case thumbnailUnavailable
    /// Server thumbnail queue is full (`busy`); retry after brief backoff.
    case busy
    /// Referenced file was deleted or moved (`not_found`).
    case notFound
    /// File is empty, not a regular file, or not a supported raster format (`invalid_image`).
    case invalidImage
    /// File exceeds the 25 MiB inline image cap (`image_too_large`).
    case imageTooLarge
    /// Path is not referenced in an assistant reply of this transcript (`image_not_referenced`).
    case notReferenced
    /// Referenced file changed on disk since this reply's preview was fetched.
    case imageChanged
    /// Malformed response, invalid base64, chunk mismatch, size overflow, or SHA-256 mismatch.
    case invalidData
    /// Any other daemon refusal (`guest_forbidden`, `agent_not_found`, etc.).
    case refused(APIError)

    init(_ error: APIError) {
        switch error.code {
        case "transcript_images_unsupported":
            self = .unsupported
        case "thumbnail_unavailable":
            self = .thumbnailUnavailable
        case "busy":
            self = .busy
        case "not_found":
            self = .notFound
        case "invalid_image":
            self = .invalidImage
        case "image_too_large":
            self = .imageTooLarge
        case "image_not_referenced":
            self = .notReferenced
        case "invalid_request"
            where error.message.lowercased().contains("unknown variant")
                && error.message.contains("agent.transcript.image"):
            self = .unsupported
        default:
            self = .refused(error)
        }
    }

    /// True when retrying later may succeed (transient server busy state or
    /// corrupt/undecodable transfer).
    public var isRetryable: Bool {
        switch self {
        case .busy, .thumbnailUnavailable, .invalidData:
            return true
        case .unsupported, .notFound, .invalidImage, .imageTooLarge, .notReferenced, .imageChanged, .refused:
            return false
        }
    }
}

enum TranscriptImageDigest {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func normalizedSHA256(_ raw: String) -> String? {
        let lower = raw.lowercased()
        guard lower.utf8.count == 64 else { return nil }
        for b in lower.utf8 {
            let isHex = (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
            if !isHex { return nil }
        }
        return lower
    }
}
