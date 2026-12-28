import Foundation

// MARK: - Wire models (`SITE-API.md`, `herdr#1056`)

/// How the server discovered or authorized a loopback site for an agent pane.
public enum SiteSource: String, Codable, Equatable, Hashable, Sendable {
    case processTree = "process_tree"
    case paneEnv = "pane_env"
    case ownerPort = "owner_port"
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SiteSource(rawValue: raw) ?? .unknown
    }
}

/// One live loopback site exposed by `site.list` / `site.open_port`.
public struct SiteInfo: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let paneID: String
    public let port: Int
    public let scheme: String
    public let hostLabel: String
    public let pid: Int?
    public let process: String?
    public let startedUnixMs: UInt64?
    public let source: SiteSource

    enum CodingKeys: String, CodingKey {
        case id
        case paneID = "pane_id"
        case port
        case scheme
        case hostLabel = "host_label"
        case pid
        case process
        case startedUnixMs = "started_unix_ms"
        case source
    }

    public init(
        id: String,
        paneID: String,
        port: Int,
        scheme: String = "http",
        hostLabel: String,
        pid: Int? = nil,
        process: String? = nil,
        startedUnixMs: UInt64? = nil,
        source: SiteSource = .processTree
    ) {
        self.id = id
        self.paneID = paneID
        self.port = port
        self.scheme = scheme
        self.hostLabel = hostLabel
        self.pid = pid
        self.process = process
        self.startedUnixMs = startedUnixMs
        self.source = source
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        paneID = try c.decode(String.self, forKey: .paneID)
        port = try c.decode(Int.self, forKey: .port)
        scheme = try c.decodeIfPresent(String.self, forKey: .scheme) ?? "http"
        hostLabel = try c.decodeIfPresent(String.self, forKey: .hostLabel) ?? "localhost:\(port)"
        pid = try c.decodeIfPresent(Int.self, forKey: .pid)
        process = try c.decodeIfPresent(String.self, forKey: .process)
        startedUnixMs = try c.decodeIfPresent(UInt64.self, forKey: .startedUnixMs)
        source = try c.decodeIfPresent(SiteSource.self, forKey: .source) ?? .unknown
    }
}

/// One HTTP header name/value pair on `site.http` / `site.http.stream` / `site.ws.open`.
public struct SiteHeader: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// Result of `site.list`.
public struct SiteListResult: Decodable, Equatable, Sendable {
    public let sites: [SiteInfo]
    public let revision: UInt64

    public init(sites: [SiteInfo], revision: UInt64) {
        self.sites = sites
        self.revision = revision
    }
}

/// Result of `site.open_port`.
public struct SiteOpenedResult: Decodable, Equatable, Sendable {
    public let site: SiteInfo
    public let revision: UInt64

    public init(site: SiteInfo, revision: UInt64) {
        self.site = site
        self.revision = revision
    }
}

/// Result of `site.http` (bounded HTTP/1.1 response; bytes are never decompressed).
public struct SiteHTTPResponse: Decodable, Equatable, Sendable {
    public let status: Int
    public let headers: [SiteHeader]
    public let bodyBase64: String
    public let truncated: Bool
    public let externalRedirect: String?

    enum CodingKeys: String, CodingKey {
        case status, headers
        case bodyBase64 = "body_base64"
        case truncated
        case externalRedirect = "external_redirect"
    }

    public init(
        status: Int,
        headers: [SiteHeader],
        bodyBase64: String,
        truncated: Bool = false,
        externalRedirect: String? = nil
    ) {
        self.status = status
        self.headers = headers
        self.bodyBase64 = bodyBase64
        self.truncated = truncated
        self.externalRedirect = externalRedirect
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decode(Int.self, forKey: .status)
        headers = try c.decodeIfPresent([SiteHeader].self, forKey: .headers) ?? []
        bodyBase64 = try c.decodeIfPresent(String.self, forKey: .bodyBase64) ?? ""
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        externalRedirect = try c.decodeIfPresent(String.self, forKey: .externalRedirect)
    }

    public var bodyData: Data {
        Data(base64Encoded: bodyBase64) ?? Data()
    }
}

/// One NDJSON line decoded from `site.http.stream`.
public enum SiteHTTPStreamEvent: Equatable, Sendable {
    case opened(status: Int, headers: [SiteHeader], externalRedirect: String?)
    case chunk(Data)
    case end(bytesSent: UInt64, truncated: Bool)
    case error(code: String, message: String)
    case unknown

    public static func decode(_ line: String) throws -> SiteHTTPStreamEvent {
        let data = Data(line.utf8)
        let decoder = JSONDecoder()
        if let probe = try? decoder.decode(TypeProbe.self, from: data), let kind = probe.type {
            switch kind {
            case "chunk":
                let payload = try decoder.decode(ChunkLine.self, from: data)
                return .chunk(Data(base64Encoded: payload.dataBase64) ?? Data())
            case "end":
                let payload = try decoder.decode(EndLine.self, from: data)
                return .end(bytesSent: payload.bytesSent ?? 0, truncated: payload.truncated ?? false)
            case "error":
                let payload = try decoder.decode(StreamErrorLine.self, from: data)
                return .error(code: payload.error.code, message: payload.error.message)
            default:
                break
            }
        }
        if let err = try? decoder.decode(ErrorEnvelope.self, from: data) {
            throw err.error
        }
        if let envelope = try? decoder.decode(OpenedEnvelope.self, from: data),
           envelope.result.type == "site_http_stream_opened" {
            return .opened(
                status: envelope.result.status,
                headers: envelope.result.headers ?? [],
                externalRedirect: envelope.result.externalRedirect
            )
        }
        return .unknown
    }

    private struct OpenedEnvelope: Decodable {
        struct Result: Decodable {
            let type: String
            let status: Int
            let headers: [SiteHeader]?
            let externalRedirect: String?
            enum CodingKeys: String, CodingKey {
                case type, status, headers
                case externalRedirect = "external_redirect"
            }
        }
        let result: Result
    }

    private struct TypeProbe: Decodable { let type: String? }

    private struct ChunkLine: Decodable {
        let dataBase64: String
        enum CodingKeys: String, CodingKey { case dataBase64 = "data_base64" }
    }

    private struct EndLine: Decodable {
        let bytesSent: UInt64?
        let truncated: Bool?
        enum CodingKeys: String, CodingKey {
            case bytesSent = "bytes_sent"
            case truncated
        }
    }

    private struct StreamErrorLine: Decodable {
        struct Body: Decodable { let code: String; let message: String }
        let error: Body
    }
}

/// Handshake result of `site.ws.open`.
public struct SiteWSOpened: Decodable, Equatable, Sendable {
    public let protocolName: String?
    public let headers: [SiteHeader]

    enum CodingKeys: String, CodingKey {
        case protocolName = "protocol"
        case headers
    }

    public init(protocolName: String? = nil, headers: [SiteHeader] = []) {
        self.protocolName = protocolName
        self.headers = headers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protocolName = try c.decodeIfPresent(String.self, forKey: .protocolName)
        headers = try c.decodeIfPresent([SiteHeader].self, forKey: .headers) ?? []
    }
}

/// Bidirectional NDJSON frame for `site.ws.open`.
public enum SiteWSFrame: Equatable, Sendable {
    case text(String)
    case binary(Data)
    case ping(Data?)
    case pong(Data?)
    case close(code: Int?, reason: String?)
    case error(code: String, message: String)

    public func encodeLine() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let payload: WireFrame
        switch self {
        case .text(let s):
            payload = WireFrame(op: "text", data: s, dataBase64: nil, code: nil, reason: nil)
        case .binary(let d):
            payload = WireFrame(op: "binary", data: nil, dataBase64: d.base64EncodedString(), code: nil, reason: nil)
        case .ping(let d):
            payload = WireFrame(op: "ping", data: nil, dataBase64: d?.base64EncodedString(), code: nil, reason: nil)
        case .pong(let d):
            payload = WireFrame(op: "pong", data: nil, dataBase64: d?.base64EncodedString(), code: nil, reason: nil)
        case .close(let code, let reason):
            payload = WireFrame(op: "close", data: nil, dataBase64: nil, code: code, reason: reason)
        case .error:
            payload = WireFrame(op: "close", data: nil, dataBase64: nil, code: 1000, reason: nil)
        }
        return String(decoding: try encoder.encode(payload), as: UTF8.self)
    }

    public static func decodeLine(_ line: String) -> SiteWSFrame? {
        guard let data = line.data(using: .utf8),
              let wire = try? JSONDecoder().decode(WireDecode.self, from: data)
        else { return nil }
        switch wire.op {
        case "text":
            return .text(wire.data ?? "")
        case "binary":
            return .binary(wire.dataBase64.flatMap { Data(base64Encoded: $0) } ?? Data())
        case "ping":
            return .ping(wire.dataBase64.flatMap { Data(base64Encoded: $0) })
        case "pong":
            return .pong(wire.dataBase64.flatMap { Data(base64Encoded: $0) })
        case "close":
            return .close(code: wire.code, reason: wire.reason)
        case "error":
            if let err = wire.error {
                return .error(code: err.code, message: err.message)
            }
            return .error(code: "site_closed", message: "site closed")
        default:
            return nil
        }
    }

    private struct WireFrame: Encodable {
        let op: String
        let data: String?
        let dataBase64: String?
        let code: Int?
        let reason: String?

        enum CodingKeys: String, CodingKey {
            case op, data, code, reason
            case dataBase64 = "data_base64"
        }
    }

    private struct WireDecode: Decodable {
        struct Err: Decodable { let code: String; let message: String }
        let op: String
        let data: String?
        let dataBase64: String?
        let code: Int?
        let reason: String?
        let error: Err?

        enum CodingKeys: String, CodingKey {
            case op, data, code, reason, error
            case dataBase64 = "data_base64"
        }
    }
}

/// Result of `site.close`.
public struct SiteClosedResult: Decodable, Equatable, Sendable {
    public let closedTunnels: Int

    enum CodingKeys: String, CodingKey {
        case closedTunnels = "closed_tunnels"
    }

    public init(closedTunnels: Int) {
        self.closedTunnels = closedTunnels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        closedTunnels = try c.decodeIfPresent(Int.self, forKey: .closedTunnels) ?? 0
    }
}

/// Notification pushed on `site.list_changed`.
public struct SiteListChangedEvent: Decodable, Equatable, Sendable {
    public let paneID: String
    public let revision: UInt64

    enum CodingKeys: String, CodingKey {
        case paneID = "pane_id"
        case revision
    }

    public init(paneID: String, revision: UInt64) {
        self.paneID = paneID
        self.revision = revision
    }
}

/// Decoded line on a `site.list_changed` subscription stream.
public enum SiteListStreamLine: Equatable, Sendable {
    case started
    case listChanged(SiteListChangedEvent)
    case other

    public static func decode(_ line: String) throws -> SiteListStreamLine {
        let data = Data(line.utf8)
        let decoder = JSONDecoder()
        if let err = try? decoder.decode(ErrorEnvelope.self, from: data) { throw err.error }
        guard let probe = try? decoder.decode(Probe.self, from: data) else { return .other }
        if probe.result?.type == "subscription_started" { return .started }
        guard let rawEvent = probe.event else { return .other }
        if rawEvent.replacingOccurrences(of: ".", with: "_") == "site_list_changed",
           let payload = try? decoder.decode(Payload.self, from: data) {
            return .listChanged(payload.data)
        }
        return .other
    }

    private struct Probe: Decodable {
        struct Result: Decodable { let type: String? }
        let event: String?
        let result: Result?
    }

    private struct Payload: Decodable {
        let data: SiteListChangedEvent
    }
}

// MARK: - Internal wire request parameter structs

struct SiteListParams: Encodable {
    let target: String?
}

struct SiteOpenPortParams: Encodable {
    let paneID: String
    let port: Int
    enum CodingKeys: String, CodingKey {
        case paneID = "pane_id"
        case port
    }
}

struct SiteHTTPParams: Encodable {
    let paneID: String
    let siteID: String
    let method: String
    let path: String
    let headers: [SiteHeader]
    let bodyBase64: String?
    let maxBodyBytes: Int?

    enum CodingKeys: String, CodingKey {
        case paneID = "pane_id"
        case siteID = "site_id"
        case method, path, headers
        case bodyBase64 = "body_base64"
        case maxBodyBytes = "max_body_bytes"
    }
}

struct SiteHTTPStreamParams: Encodable {
    let paneID: String
    let siteID: String
    let method: String
    let path: String
    let headers: [SiteHeader]
    let bodyBase64: String?
    let streamBody: Bool
    let maxBodyBytes: Int?
    let download: Bool

    enum CodingKeys: String, CodingKey {
        case paneID = "pane_id"
        case siteID = "site_id"
        case method, path, headers
        case bodyBase64 = "body_base64"
        case streamBody = "stream_body"
        case maxBodyBytes = "max_body_bytes"
        case download
    }
}

struct SiteWSOpenParams: Encodable {
    let paneID: String
    let siteID: String
    let path: String
    let headers: [SiteHeader]
    let subprotocols: [String]

    enum CodingKeys: String, CodingKey {
        case paneID = "pane_id"
        case siteID = "site_id"
        case path, headers, subprotocols
    }
}

struct SiteCloseParams: Encodable {
    let paneID: String
    let siteID: String
    enum CodingKeys: String, CodingKey {
        case paneID = "pane_id"
        case siteID = "site_id"
    }
}

// MARK: - T5 Seam (`SiteProxyClient` & `SiteWSConnection`)

/// Duplex WebSocket tunnel seam returned by `SiteProxyClient.siteWSOpen`.
public protocol SiteWSConnection: Sendable {
    func start() async throws -> SiteWSOpened
    var incoming: AsyncStream<SiteWSFrame> { get }
    func send(_ frame: SiteWSFrame) async throws
    func close() async
}

/// Client seam for Step 4 Live Browser (`SPEC-step3-4` §6 T5).
public protocol SiteProxyClient: Sendable {
    func siteProxyCapable() async -> Bool
    func siteList(target: String?) async throws -> SiteListResult
    func siteOpenPort(paneID: String, port: Int) async throws -> SiteOpenedResult
    func siteHTTP(
        paneID: String,
        siteID: String,
        method: String,
        path: String,
        headers: [SiteHeader],
        bodyBase64: String?,
        maxBodyBytes: Int?
    ) async throws -> SiteHTTPResponse
    func siteHTTPStream(
        paneID: String,
        siteID: String,
        method: String,
        path: String,
        headers: [SiteHeader],
        bodyBase64: String?,
        maxBodyBytes: Int?,
        download: Bool
    ) -> AsyncThrowingStream<SiteHTTPStreamEvent, Error>
    func siteWSOpen(
        paneID: String,
        siteID: String,
        path: String,
        headers: [SiteHeader],
        subprotocols: [String]
    ) async -> (any SiteWSConnection)?
    func siteClose(paneID: String, siteID: String) async throws -> SiteClosedResult
    func subscribeSiteListChanged(paneID: String?) -> AsyncThrowingStream<SiteListStreamLine, Error>
    func dropReusedSessionForNetworkSwitch() async
}

public extension SiteProxyClient {
    func siteWSOpen(
        paneID: String,
        siteID: String,
        path: String,
        headers: [SiteHeader],
        subprotocols: [String]
    ) async -> (any SiteWSConnection)? {
        nil
    }
}

/// Central client-side authorization guard for the Step 4 live browser (`SPEC-step3-4` §3.2, `SITE-API.md` §1 & §5).
///
/// Local sites are never available for federated peer agents (`machineID != nil` or `paneID`
/// containing `/`), and `site.open_port` is strictly owner-only (never guests, even when the
/// server grants `share_sites: true`).
public enum SiteProxyAccess {
    /// True when `paneID` refers to a local pane on the connected host rather than a federated peer.
    public static func isLocalPane(paneID: String, machineID: String? = nil) -> Bool {
        if let machineID, !machineID.isEmpty { return false }
        return !paneID.contains("/")
    }

    /// True when the Browser tool may be offered or opened for this pane.
    /// For guests, `siteProxyCapable` is advertised by the server only when `share_sites: true`.
    public static func canUseBrowser(
        siteProxyCapable: Bool,
        paneID: String,
        machineID: String? = nil
    ) -> Bool {
        siteProxyCapable && isLocalPane(paneID: paneID, machineID: machineID)
    }

    /// True when the user may call `site.open_port` to authorize an arbitrary loopback port.
    public static func canOpenPort(
        isGuest: Bool,
        siteProxyCapable: Bool,
        paneID: String,
        machineID: String? = nil
    ) -> Bool {
        !isGuest && canUseBrowser(siteProxyCapable: siteProxyCapable, paneID: paneID, machineID: machineID)
    }
}

// MARK: - Address Bar Parser

/// Parsed result of a URL or `localhost:PORT` entered in the Live Browser address bar.
public enum SiteAddressTarget: Equatable, Sendable {
    /// Owner typed a loopback address (`localhost:8080`, `127.0.0.1:5173`, `[::1]:3000`).
    case localPort(port: Int, path: String)
    /// Public HTTP(S) web page rendered in the clean `.nonPersistent()` WKWebView.
    case publicURL(URL)
    /// Disallowed scheme or malformed address.
    case rejected(reason: String)
}

public enum SiteAddressParser {
    /// Schemes permitted in the live browser address bar. `file:`, `javascript:`, `data:`,
    /// `blob:` and other non-web schemes are always refused.
    private static let allowedSchemes: Set<String> = ["http", "https"]

    public static func parse(_ rawInput: String, activeLocalPort: Int? = nil) -> SiteAddressTarget {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .rejected(reason: "Enter a web address or localhost:port.")
        }
        // Reject embedded control characters or whitespace.
        if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || CharacterSet.whitespacesAndNewlines.contains($0) }) {
            return .rejected(reason: "Invalid address.")
        }

        // Typed relative path (e.g. `/about` or `/items/5?q=1`) navigates on the active local site.
        if trimmed.hasPrefix("/") {
            guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("/\\"), !trimmed.contains("\\") else {
                return .rejected(reason: "Enter a valid web address.")
            }
            if let port = activeLocalPort, port >= 1 && port <= 65535 {
                return .localPort(port: port, path: trimmed)
            }
            return .rejected(reason: "Enter a valid web address.")
        }

        // Check explicit scheme if present before any `/` or `?` or `#`, distinguishing `localhost:5173`.
        let lower = trimmed.lowercased()
        let candidate: String
        if let colonIdx = trimmed.firstIndex(of: ":") {
            let prefix = String(lower[..<colonIdx])
            let afterColon = trimmed[trimmed.index(after: colonIdx)...]
            if afterColon.hasPrefix("//") {
                if !allowedSchemes.contains(prefix) {
                    return .rejected(reason: "Only http and https addresses are supported.")
                }
                candidate = trimmed
            } else if prefix == "localhost" || prefix == "127.0.0.1" {
                candidate = "http://" + trimmed
            } else if trimmed.hasPrefix("[::1]:") {
                candidate = "http://" + trimmed
            } else if ["javascript", "data", "file", "blob", "about", "ftp", "ftps", "ws", "wss", "tel", "mailto"].contains(prefix) {
                return .rejected(reason: "Only http and https addresses are supported.")
            } else {
                candidate = "https://" + trimmed
            }
        } else if lower == "localhost" || lower.hasPrefix("localhost/") || lower == "127.0.0.1" || lower.hasPrefix("127.0.0.1/") {
            return .rejected(reason: "Include a port number, like localhost:5173.")
        } else {
            candidate = "https://" + trimmed
        }

        guard let comps = URLComponents(string: candidate),
              let scheme = comps.scheme?.lowercased(),
              allowedSchemes.contains(scheme),
              let host = comps.host?.lowercased(),
              !host.isEmpty
        else {
            return .rejected(reason: "Enter a valid web address.")
        }

        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" {
            guard let port = comps.port, port >= 1 && port <= 65535 else {
                return .rejected(reason: "Include a port number, like localhost:5173.")
            }
            var path = comps.percentEncodedPath
            if path.isEmpty { path = "/" }
            if let q = comps.percentEncodedQuery, !q.isEmpty { path += "?\(q)" }
            return .localPort(port: port, path: path)
        }

        guard let url = comps.url else {
            return .rejected(reason: "Enter a valid web address.")
        }
        return .publicURL(url)
    }
}

// MARK: - Loopback Security Policy (`SPEC-step3-4` §9.11)

/// Enforces all security invariants for the per-tab `127.0.0.1:<port>` loopback bridge on iOS/macOS
/// (`SPEC-step3-4` §9.11):
/// - Strictly `127.0.0.1:<port>` Host header (no `*.localhost` names).
/// - Distinct port and distinct per-tab `HttpOnly; SameSite=Strict` cookie name per tab.
/// - One-time start URL path (`/__herdr_start/<token>`) mints the cookie once and refuses replay.
/// - Refuses `Sec-Fetch-Site: cross-site` and foreign `Origin` headers.
/// - Always emits `Referrer-Policy: no-referrer` and `Content-Security-Policy` frame-ancestors guard.
public struct SiteLoopbackPolicy: Sendable {
    public let boundPort: UInt16
    public let cookieName: String
    public let cookieValue: String
    public let startToken: String
    private var startTokenConsumed: Bool = false

    public enum Decision: Equatable, Sendable {
        /// One-time start URL validated: reply `302` to `redirectPath` with `Set-Cookie`.
        case issueCookieAndRedirect(setCookieHeader: String, location: String)
        /// Authenticated normal HTTP or WebSocket request.
        case allow
        /// Rejected with HTTP status and plain reason.
        case deny(status: Int, reason: String)
    }

    public init(
        boundPort: UInt16,
        cookieSuffix: String = SiteLoopbackPolicy.randomHex(bytes: 8),
        cookieValue: String = SiteLoopbackPolicy.randomHex(bytes: 24),
        startToken: String = SiteLoopbackPolicy.randomHex(bytes: 24)
    ) {
        self.boundPort = boundPort
        self.cookieName = "__herdr_site_\(cookieSuffix)"
        self.cookieValue = cookieValue
        self.startToken = startToken
    }

    /// The one-time URL loaded into the tab's `WKWebView` to bootstrap its `HttpOnly; SameSite=Strict` cookie.
    public func oneTimeStartURL(redirectTo path: String = "/") -> URL {
        let safePath = Self.sanitizeRedirectPath(path)
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(boundPort)
        comps.path = "/__herdr_start/\(startToken)"
        if safePath != "/" {
            comps.queryItems = [URLQueryItem(name: "next", value: safePath)]
        }
        return comps.url!
    }

    /// Standard response security headers added to every loopback response (`SPEC-step3-4` §9.11).
    public static let securityResponseHeaders: [(String, String)] = [
        ("Referrer-Policy", "no-referrer"),
        ("X-Content-Type-Options", "nosniff"),
        ("Content-Security-Policy", "frame-ancestors 'none'"),
    ]

    /// Validates an HTTP header name against RFC 7230 §3.2.6 `token` (`1*tchar`).
    public static func isValidHeaderName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        for b in name.utf8 {
            switch b {
            case UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "!"), UInt8(ascii: "#"), UInt8(ascii: "$"), UInt8(ascii: "%"),
                 UInt8(ascii: "&"), UInt8(ascii: "'"), UInt8(ascii: "*"), UInt8(ascii: "+"),
                 UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "^"), UInt8(ascii: "_"),
                 UInt8(ascii: "`"), UInt8(ascii: "|"), UInt8(ascii: "~"):
                continue
            default:
                return false
            }
        }
        return true
    }

    /// Validates an HTTP header value: rejects CR, LF, and NUL bytes.
    public static func isValidHeaderValue(_ value: String) -> Bool {
        !value.utf8.contains { $0 == 0x00 || $0 == 0x0A || $0 == 0x0D }
    }

    /// Removes `frame-ancestors` directives from an upstream `Content-Security-Policy` value
    /// while preserving all other directives of the site's own CSP.
    public static func stripFrameAncestors(fromCSP value: String) -> String? {
        let policies = value.split(separator: ",", omittingEmptySubsequences: false)
        var cleanedPolicies: [String] = []
        for policy in policies {
            let directives = policy.split(separator: ";", omittingEmptySubsequences: false)
            var kept: [String] = []
            for rawDir in directives {
                let trimmed = rawDir.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let directiveName = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).first?.lowercased() ?? ""
                if directiveName == "frame-ancestors" { continue }
                kept.append(trimmed)
            }
            if !kept.isEmpty {
                cleanedPolicies.append(kept.joined(separator: "; "))
            }
        }
        let joined = cleanedPolicies.joined(separator: ", ")
        return joined.isEmpty ? nil : joined
    }

    /// Validates an external redirect URL: only `http` and `https` with a non-empty host are allowed.
    public static func validatedExternalRedirectURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty,
              let url = comps.url
        else { return nil }
        return url
    }

    /// Formats an external redirect notice label showing scheme and host (plus non-default port).
    public static func externalRedirectDisplayLabel(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? "https"
        let host = url.host ?? url.absoluteString
        if let port = url.port {
            let isDefault = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            return isDefault ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// True when an upstream `site.http.stream` error code means the target local site stopped or
    /// is no longer listening (`SITE-API.md` §6).
    public static func isSiteStoppedErrorCode(_ code: String) -> Bool {
        switch code {
        case "site_not_found", "site_closed", "site_upstream_failed":
            return true
        default:
            return false
        }
    }

    /// Parsed incoming loopback HTTP/1.1 request head.
    public struct ParsedHTTPHead: Equatable, Sendable {
        public let method: String
        public let path: String
        public let headers: [(name: String, value: String)]
        public let contentLength: Int

        public init(
            method: String,
            path: String,
            headers: [(name: String, value: String)],
            contentLength: Int
        ) {
            self.method = method
            self.path = path
            self.headers = headers
            self.contentLength = contentLength
        }

        public static func == (lhs: ParsedHTTPHead, rhs: ParsedHTTPHead) -> Bool {
            lhs.method == rhs.method &&
            lhs.path == rhs.path &&
            lhs.contentLength == rhs.contentLength &&
            lhs.headers.count == rhs.headers.count &&
            zip(lhs.headers, rhs.headers).allSatisfy { $0.name == $1.name && $0.value == $1.value }
        }
    }

    public enum HTTPHeadParseResult: Equatable, Sendable {
        case ok(ParsedHTTPHead)
        case badRequest(String)
        case notImplemented(String)
    }

    /// Parses an incoming loopback HTTP/1.1 request head, rejecting `Transfer-Encoding`,
    /// duplicate or malformed `Content-Length`, and invalid header names/values.
    public static func parseHTTPHead(_ data: Data) -> HTTPHeadParseResult {
        guard let text = String(data: data, encoding: .utf8) else {
            return .badRequest("Invalid UTF-8 in request headers")
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return .badRequest("Missing request line")
        }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else {
            return .badRequest("Malformed request line")
        }
        let method = String(parts[0])
        let path = String(parts[1])
        guard isValidHeaderName(method), !path.isEmpty, isValidHeaderValue(path) else {
            return .badRequest("Invalid method or request target")
        }
        var headers: [(String, String)] = []
        var contentLength: Int?
        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .badRequest("Malformed header line")
            }
            let name = String(line[..<colon])
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard isValidHeaderName(name), isValidHeaderValue(value) else {
                return .badRequest("Invalid header name or value")
            }
            let lower = name.lowercased()
            if lower == "transfer-encoding" {
                return .notImplemented("Transfer-Encoding is not supported on loopback requests")
            }
            if lower == "content-length" {
                if contentLength != nil {
                    return .badRequest("Duplicate Content-Length header")
                }
                guard !value.isEmpty,
                      value.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
                      let parsed = Int(value), parsed >= 0
                else {
                    return .badRequest("Invalid Content-Length header")
                }
                contentLength = parsed
            }
            headers.append((name, value))
        }
        return .ok(ParsedHTTPHead(method: method, path: path, headers: headers, contentLength: contentLength ?? 0))
    }

    /// Filters incoming client headers before forwarding to the upstream dev server.
    ///
    /// When `upstreamPort` is provided, rewrites same-origin `Origin` (`http://127.0.0.1:<bridgePort>`
    /// or `null` from a `Referrer-Policy: no-referrer` form POST) and `Referer` to
    /// `http://localhost:<upstreamPort>` so upstream CSRF checks (e.g. Django) match `Host`.
    public static func filteredUpstreamHeaders(
        _ headers: [(name: String, value: String)],
        bridgePort: UInt16? = nil,
        upstreamPort: Int? = nil
    ) -> [SiteHeader] {
        let strip: Set<String> = [
            "host", "connection", "proxy-connection", "keep-alive", "transfer-encoding", "content-length", "upgrade",
            "sec-websocket-key", "sec-websocket-version", "sec-websocket-extensions", "sec-websocket-protocol",
        ]
        let upstreamOrigin = upstreamPort.map { "http://localhost:\($0)" }
        let bridgeOrigin = bridgePort.map { "http://127.0.0.1:\($0)" }

        return headers.compactMap { pair in
            guard isValidHeaderName(pair.name), isValidHeaderValue(pair.value) else { return nil }
            let lower = pair.name.lowercased()
            if strip.contains(lower) { return nil }
            // Strip our internal loopback auth cookie before forwarding to the agent's dev server.
            if lower == "cookie" {
                let filtered = pair.value
                    .split(separator: ";")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.hasPrefix("__herdr_site_") }
                    .joined(separator: "; ")
                return filtered.isEmpty ? nil : SiteHeader(name: pair.name, value: filtered)
            }
            if lower == "origin", let upstreamOrigin {
                let val = pair.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if val == "null" || (bridgeOrigin != nil && val == bridgeOrigin) {
                    return SiteHeader(name: pair.name, value: upstreamOrigin)
                }
                return nil
            }
            if lower == "referer", let upstreamOrigin, let bridgeOrigin {
                let trimmed = pair.value.trimmingCharacters(in: .whitespacesAndNewlines)
                let lowered = trimmed.lowercased()
                if lowered == bridgeOrigin {
                    return SiteHeader(name: pair.name, value: upstreamOrigin + "/")
                }
                if lowered.hasPrefix(bridgeOrigin + "/") {
                    let suffix = trimmed.dropFirst(bridgeOrigin.count)
                    return SiteHeader(name: pair.name, value: upstreamOrigin + suffix)
                }
                return nil
            }
            return SiteHeader(name: pair.name, value: pair.value)
        }
    }

    /// Convenience instance overload using this policy's `boundPort`.
    public func filteredUpstreamHeaders(
        _ headers: [(name: String, value: String)],
        upstreamPort: Int?
    ) -> [SiteHeader] {
        Self.filteredUpstreamHeaders(headers, bridgePort: boundPort, upstreamPort: upstreamPort)
    }

    /// Whether an HTTP/1.1 response for `(status, method)` may carry a message body
    /// (RFC 7230 §3.3.3: `1xx`, `204`, `304`, and responses to `HEAD` must not send a body
    /// or `Transfer-Encoding: chunked`).
    public static func responseHasBody(status: Int, method: String = "GET") -> Bool {
        if method.uppercased() == "HEAD" { return false }
        if (100...199).contains(status) || status == 204 || status == 304 { return false }
        return true
    }

    /// Sanitizes an upstream `Set-Cookie` header for `127.0.0.1:<port>`:
    /// - Drops any cookie attempting to clobber our internal `__herdr_site_*` auth cookie.
    /// - Strips `Domain=localhost` / `Domain=.localhost` / `Domain=127.0.0.1` so `WKWebView`
    ///   accepts the site's cookies (keeping non-`HttpOnly` cookies readable via `document.cookie`
    ///   and `HttpOnly` cookies hidden).
    public static func sanitizeUpstreamSetCookie(_ value: String) -> String? {
        let parts = value.split(separator: ";", omittingEmptySubsequences: false)
        guard let first = parts.first else { return nil }
        let pair = first.trimmingCharacters(in: .whitespaces)
        guard let eq = pair.firstIndex(of: "=") else { return nil }
        let name = pair[..<eq].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.lowercased().hasPrefix("__herdr_site_") else {
            return nil
        }
        var kept: [String] = [pair]
        for rawAttr in parts.dropFirst() {
            let attr = rawAttr.trimmingCharacters(in: .whitespaces)
            guard !attr.isEmpty else { continue }
            if let attrEq = attr.firstIndex(of: "=") {
                let attrName = attr[..<attrEq].trimmingCharacters(in: .whitespaces).lowercased()
                let attrVal = attr[attr.index(after: attrEq)...].trimmingCharacters(in: .whitespaces).lowercased()
                if attrName == "domain" && (attrVal == "localhost" || attrVal == ".localhost" || attrVal == "127.0.0.1") {
                    continue
                }
            }
            kept.append(attr)
        }
        return kept.joined(separator: "; ")
    }

    /// Serializes an HTTP/1.1 response head for the loopback bridge, dropping invalid headers,
    /// stripping hop-by-hop/overridden headers after token validation, preserving non-frame-ancestors
    /// site CSP directives, sanitizing upstream `Set-Cookie`, and always enforcing
    /// `securityResponseHeaders` (`frame-ancestors 'none'`).
    public static func buildChunkedResponseHead(
        status: Int,
        headers: [SiteHeader],
        method: String = "GET"
    ) -> Data {
        let strip: Set<String> = [
            "transfer-encoding", "content-length", "connection", "keep-alive",
            "referrer-policy", "x-content-type-options",
        ]
        let safeStatus = (100...599).contains(status) ? status : 502
        var out = "HTTP/1.1 \(safeStatus) OK\r\n"
        for h in headers {
            guard isValidHeaderName(h.name), isValidHeaderValue(h.value) else { continue }
            let lk = h.name.lowercased()
            if strip.contains(lk) { continue }
            if lk == "content-security-policy" {
                if let preserved = stripFrameAncestors(fromCSP: h.value) {
                    out += "Content-Security-Policy: \(preserved)\r\n"
                }
                continue
            }
            if lk == "set-cookie" {
                if let cleaned = sanitizeUpstreamSetCookie(h.value) {
                    out += "Set-Cookie: \(cleaned)\r\n"
                }
                continue
            }
            out += "\(h.name): \(h.value)\r\n"
        }
        for (k, v) in securityResponseHeaders {
            out += "\(k): \(v)\r\n"
        }
        if responseHasBody(status: safeStatus, method: method) {
            out += "Transfer-Encoding: chunked\r\n"
        }
        out += "Connection: close\r\n\r\n"
        return Data(out.utf8)
    }

    /// Evaluates an incoming loopback HTTP (or WebSocket upgrade) request.
    public mutating func evaluate(
        path: String,
        headers: [(name: String, value: String)]
    ) -> Decision {
        // Reject duplicate security-critical headers instead of last-header-wins.
        var hostValue: String?
        var secFetchSiteValue: String?
        var originValue: String?
        var cookieParts: [String] = []

        for (rawName, rawValue) in headers {
            guard Self.isValidHeaderName(rawName), Self.isValidHeaderValue(rawValue) else {
                return .deny(status: 400, reason: "invalid header")
            }
            let lk = rawName.lowercased()
            switch lk {
            case "host":
                if hostValue != nil { return .deny(status: 403, reason: "duplicate host header") }
                hostValue = rawValue
            case "sec-fetch-site":
                if secFetchSiteValue != nil { return .deny(status: 403, reason: "duplicate sec-fetch-site header") }
                secFetchSiteValue = rawValue
            case "origin":
                if originValue != nil { return .deny(status: 403, reason: "duplicate origin header") }
                originValue = rawValue
            case "cookie":
                cookieParts.append(rawValue)
            default:
                break
            }
        }

        // 1. Strict Host check: MUST be `127.0.0.1:<boundPort>` (never `*.localhost`, never another host/port).
        let expectedHost = "127.0.0.1:\(boundPort)"
        guard let host = hostValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              host == expectedHost
        else {
            return .deny(status: 403, reason: "forbidden host")
        }

        // 2. Refuse `Sec-Fetch-Site: cross-site`.
        let normalizedSFS = secFetchSiteValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedSFS == "cross-site" {
            return .deny(status: 403, reason: "cross-site request refused")
        }

        // 3. Refuse foreign `Origin` (allow absent, exact `http://127.0.0.1:<boundPort>`, or
        //    `Origin: null` ONLY when `Sec-Fetch-Site: same-origin` so ordinary HTML form POSTs
        //    under `Referrer-Policy: no-referrer` succeed while cross-site / sandboxed `Origin: null`
        //    requests remain blocked).
        let expectedOrigin = "http://127.0.0.1:\(boundPort)"
        let normalizedOrigin = originValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let origin = normalizedOrigin,
           !origin.isEmpty,
           origin != expectedOrigin {
            let allowedNullFormPost = (origin == "null" && normalizedSFS == "same-origin")
            if !allowedNullFormPost {
                return .deny(status: 403, reason: "foreign origin refused")
            }
        }

        // 4. One-time start URL handshake.
        let pathOnly = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? path
        if pathOnly.hasPrefix("/__herdr_start/") {
            if normalizedOrigin == "null" {
                return .deny(status: 403, reason: "foreign origin refused")
            }
            let supplied = String(pathOnly.dropFirst("/__herdr_start/".count))
            guard !startTokenConsumed, Self.constantTimeEquals(supplied, startToken) else {
                return .deny(status: 403, reason: "invalid or replayed start token")
            }
            startTokenConsumed = true
            let nextPath = Self.extractNextPath(from: path)
            let setCookie = "\(cookieName)=\(cookieValue); Path=/; HttpOnly; SameSite=Strict"
            return .issueCookieAndRedirect(setCookieHeader: setCookie, location: nextPath)
        }

        // 5. All other requests require the exact per-tab `HttpOnly; SameSite=Strict` cookie.
        let cookieHeader = cookieParts.joined(separator: "; ")
        guard !cookieHeader.isEmpty,
              let value = Self.cookieValue(named: cookieName, in: cookieHeader),
              Self.constantTimeEquals(value, cookieValue)
        else {
            return .deny(status: 403, reason: "missing or invalid site cookie")
        }

        return .allow
    }

    public static func randomHex(bytes count: Int) -> String {
        var rng = SystemRandomNumberGenerator()
        var out = ""
        out.reserveCapacity(count * 2)
        for _ in 0..<count {
            let b = UInt8.random(in: 0...255, using: &rng)
            out += String(format: "%02x", b)
        }
        return out
    }

    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }

    private static func cookieValue(named target: String, in header: String) -> String? {
        for part in header.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            if name == target {
                return String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func extractNextPath(from rawPath: String) -> String {
        guard let comps = URLComponents(string: "http://127.0.0.1" + rawPath),
              let next = comps.queryItems?.first(where: { $0.name == "next" })?.value
        else { return "/" }
        return sanitizeRedirectPath(next)
    }

    private static func sanitizeRedirectPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), !trimmed.hasPrefix("//"), !trimmed.hasPrefix("/\\") else {
            return "/"
        }
        if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "/"
        }
        return trimmed
    }
}

// MARK: - Live Site Lifecycle & Form Resubmission Policy

/// Result of reconciling an open local site against a refreshed `site.list` snapshot.
/// Never switches to a different port/site when the open site disappears.
public enum SiteListReconciliation: Equatable, Sendable {
    case unchanged(SiteInfo)
    case rebound(SiteInfo)
    case stopped(port: Int, hostLabel: String)

    public static func reconcile(activeSite: SiteInfo, updatedSites: [SiteInfo]) -> SiteListReconciliation {
        if let exact = updatedSites.first(where: { $0.id == activeSite.id }) {
            return .unchanged(exact)
        }
        if let samePort = updatedSites.first(where: { $0.port == activeSite.port }) {
            return .rebound(samePort)
        }
        return .stopped(port: activeSite.port, hostLabel: activeSite.hostLabel)
    }
}

/// Pure navigation policy helpers for `LiveBrowserWebView`.
public enum SiteNavigationPolicy {
    /// True when a main-frame navigation would re-send a POST form without asking the user.
    public static func requiresFormResubmissionConfirmation(
        isFormResubmitted: Bool,
        isReloadOrBackForward: Bool,
        httpMethod: String?
    ) -> Bool {
        if isFormResubmitted { return true }
        if isReloadOrBackForward, httpMethod?.uppercased() == "POST" {
            return true
        }
        return false
    }
}
