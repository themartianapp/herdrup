import Foundation

// MARK: - RFC 6455 WebSocket Handshake & Framing Codec (`SITE-API.md`, `herdr#1056`)

/// Pure, platform-independent RFC 6455 WebSocket handshake and frame codec.
///
/// Enforces `SITE-API.md` limits (4 MiB max frame/message payload), requires masked frames
/// from loopback clients, supports fragmented messages with interleaved control frames,
/// and validates close status codes and UTF-8 text payloads.
public enum WebSocketCodec {
    /// RFC 6455 §1.3 magic GUID appended to `Sec-WebSocket-Key`.
    public static let handshakeGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    /// `SITE-API.md` §3 (`site.ws.open`): 4 MiB maximum frame/message size.
    public static let maxFrameBytes = 4 * 1024 * 1024
    /// RFC 6455 §5.5: control frames MUST have payload length <= 125 bytes.
    public static let maxControlPayloadBytes = 125
}

/// RFC 6455 §5.2 frame opcodes.
public enum WebSocketOpcode: UInt8, Equatable, Hashable, Sendable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA

    public var isControl: Bool { rawValue >= 0x8 }
}

/// Decoded or encodable high-level WebSocket message (after fragment reassembly).
public enum WebSocketMessage: Equatable, Sendable {
    case text(String)
    case binary(Data)
    case ping(Data)
    case pong(Data)
    case close(code: UInt16?, reason: String)
}

/// RFC 6455 close code validation helpers (§7.4.1).
public enum WebSocketCloseCode {
    public static let normal: UInt16 = 1000
    public static let goingAway: UInt16 = 1001
    public static let protocolError: UInt16 = 1002
    public static let unsupportedData: UInt16 = 1003
    public static let invalidPayload: UInt16 = 1007
    public static let policyViolation: UInt16 = 1008
    public static let messageTooBig: UInt16 = 1009
    public static let internalError: UInt16 = 1011

    /// Returns `true` iff `code` is legal to send or receive on the wire in a Close frame (RFC 6455 §7.4.1).
    /// Codes 1004, 1005, 1006, 1015, < 1000, and >= 5000 are forbidden on the wire.
    public static func isValidWireCode(_ code: UInt16) -> Bool {
        switch code {
        case 1000...1003, 1007...1011:
            return true
        case 3000...4999:
            return true
        default:
            return false
        }
    }
}

/// Errors produced by `WebSocketFrameDecoder`.
public enum WebSocketCodecError: Error, Equatable, Sendable {
    case reservedBitsSet
    case invalidOpcode(UInt8)
    case unmaskedClientFrame
    case maskedServerFrame
    case controlFrameFragmented
    case controlFrameTooLarge(Int)
    case frameTooLarge(UInt64)
    case invalidPayloadLengthMSB
    case unexpectedContinuation
    case interleavedDataFrame
    case invalidClosePayload
    case invalidCloseCode(UInt16)
    case invalidUTF8

    /// Recommended RFC 6455 close status code for this protocol violation.
    public var closeCode: UInt16 {
        switch self {
        case .frameTooLarge:
            return WebSocketCloseCode.messageTooBig
        case .invalidUTF8:
            return WebSocketCloseCode.invalidPayload
        default:
            return WebSocketCloseCode.protocolError
        }
    }
}

// MARK: - Handshake (RFC 6455 §4.2)

public enum WebSocketHandshake {
    public struct ClientRequest: Equatable, Sendable {
        public let key: String
        public let subprotocols: [String]

        public init(key: String, subprotocols: [String] = []) {
            self.key = key
            self.subprotocols = subprotocols
        }
    }

    public enum HandshakeError: Error, Equatable, Sendable {
        case invalidMethod
        case missingUpgradeHeader
        case missingConnectionUpgrade
        case unsupportedVersion(String?)
        case invalidKey
    }

    /// Returns `true` when an HTTP request head asks to upgrade to WebSocket.
    public static func isUpgradeRequest(
        method: String,
        headers: [(name: String, value: String)]
    ) -> Bool {
        guard method.uppercased() == "GET" else { return false }
        let upgradeTokens = headerTokens(named: "upgrade", in: headers)
        let connectionTokens = headerTokens(named: "connection", in: headers)
        return upgradeTokens.contains("websocket") && connectionTokens.contains("upgrade")
    }

    /// Validates an RFC 6455 §4.2.1 client opening handshake.
    public static func parseClientRequest(
        method: String,
        headers: [(name: String, value: String)]
    ) -> Result<ClientRequest, HandshakeError> {
        guard method.uppercased() == "GET" else { return .failure(.invalidMethod) }
        guard headerTokens(named: "upgrade", in: headers).contains("websocket") else {
            return .failure(.missingUpgradeHeader)
        }
        guard headerTokens(named: "connection", in: headers).contains("upgrade") else {
            return .failure(.missingConnectionUpgrade)
        }
        let version = firstHeaderValue(named: "sec-websocket-version", in: headers)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard version == "13" else {
            return .failure(.unsupportedVersion(version))
        }
        guard let key = firstHeaderValue(named: "sec-websocket-key", in: headers)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let decoded = Data(base64Encoded: key),
              decoded.count == 16
        else {
            return .failure(.invalidKey)
        }

        var subprotocols: [String] = []
        for (name, value) in headers where name.lowercased() == "sec-websocket-protocol" {
            for part in value.split(separator: ",") {
                let token = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if !token.isEmpty { subprotocols.append(token) }
            }
        }
        return .success(ClientRequest(key: key, subprotocols: subprotocols))
    }

    /// Computes `Sec-WebSocket-Accept = Base64(SHA-1(key + GUID))` per RFC 6455 §4.2.2.
    public static func acceptKey(for clientKey: String) -> String {
        let combined = Array((clientKey + WebSocketCodec.handshakeGUID).utf8)
        let digest = SHA1.hash(combined)
        return Data(digest).base64EncodedString()
    }

    /// Serializes the HTTP/1.1 `101 Switching Protocols` server handshake response.
    public static func buildServerResponse(
        acceptKey: String,
        protocolName: String? = nil,
        extraHeaders: [(name: String, value: String)] = []
    ) -> Data {
        let strip: Set<String> = [
            "upgrade", "connection", "sec-websocket-accept", "sec-websocket-protocol",
            "sec-websocket-extensions", "content-length", "transfer-encoding",
            "referrer-policy", "x-content-type-options",
        ]
        var out = "HTTP/1.1 101 Switching Protocols\r\n"
        out += "Upgrade: websocket\r\n"
        out += "Connection: Upgrade\r\n"
        out += "Sec-WebSocket-Accept: \(sanitizeHeaderValue(acceptKey))\r\n"
        if let proto = protocolName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !proto.isEmpty,
           SiteLoopbackPolicy.isValidHeaderValue(proto) {
            out += "Sec-WebSocket-Protocol: \(proto)\r\n"
        }
        for (k, v) in extraHeaders {
            guard SiteLoopbackPolicy.isValidHeaderName(k),
                  SiteLoopbackPolicy.isValidHeaderValue(v)
            else { continue }
            let lk = k.lowercased()
            if strip.contains(lk) { continue }
            if lk == "content-security-policy" {
                if let preserved = SiteLoopbackPolicy.stripFrameAncestors(fromCSP: v) {
                    out += "Content-Security-Policy: \(preserved)\r\n"
                }
                continue
            }
            out += "\(k): \(v)\r\n"
        }
        for (k, v) in SiteLoopbackPolicy.securityResponseHeaders {
            out += "\(k): \(v)\r\n"
        }
        out += "\r\n"
        return Data(out.utf8)
    }

    private static func headerTokens(
        named target: String,
        in headers: [(name: String, value: String)]
    ) -> Set<String> {
        var tokens: Set<String> = []
        for (name, value) in headers where name.lowercased() == target {
            for part in value.split(separator: ",") {
                let t = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !t.isEmpty { tokens.insert(t) }
            }
        }
        return tokens
    }

    private static func firstHeaderValue(
        named target: String,
        in headers: [(name: String, value: String)]
    ) -> String? {
        headers.first(where: { $0.name.lowercased() == target })?.value
    }

    private static func sanitizeHeaderValue(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
    }
}

// MARK: - Streaming Frame Decoder (RFC 6455 §5)

/// Incremental RFC 6455 frame decoder with fragment reassembly and control-frame interleaving.
public struct WebSocketFrameDecoder: Sendable {
    public let requireMasked: Bool
    public let maxFrameBytes: Int

    private var buffer = Data()
    private var fragmentOpcode: WebSocketOpcode?
    private var fragmentBuffer = Data()

    public init(
        requireMasked: Bool = true,
        maxFrameBytes: Int = WebSocketCodec.maxFrameBytes
    ) {
        self.requireMasked = requireMasked
        self.maxFrameBytes = maxFrameBytes
    }

    /// Appends raw bytes read from the TCP stream.
    public mutating func append(_ data: Data) {
        if !data.isEmpty {
            buffer.append(data)
        }
    }

    /// Decodes the next complete message (or interleaved control frame) if enough bytes are buffered.
    /// Returns `nil` when more bytes are needed. Throws `WebSocketCodecError` on any protocol violation.
    public mutating func nextMessage() throws -> WebSocketMessage? {
        while true {
            guard let frame = try decodeOneFrame() else {
                return nil
            }

            if frame.opcode.isControl {
                switch frame.opcode {
                case .ping:
                    return .ping(frame.payload)
                case .pong:
                    return .pong(frame.payload)
                case .close:
                    return try parseClosePayload(frame.payload)
                default:
                    throw WebSocketCodecError.invalidOpcode(frame.opcode.rawValue)
                }
            }

            switch frame.opcode {
            case .continuation:
                guard let activeOpcode = fragmentOpcode else {
                    throw WebSocketCodecError.unexpectedContinuation
                }
                let combined = fragmentBuffer.count + frame.payload.count
                guard combined <= maxFrameBytes else {
                    throw WebSocketCodecError.frameTooLarge(UInt64(combined))
                }
                fragmentBuffer.append(frame.payload)
                if frame.fin {
                    let assembled = fragmentBuffer
                    fragmentOpcode = nil
                    fragmentBuffer = Data()
                    return try finalizeDataMessage(opcode: activeOpcode, payload: assembled)
                }
                // Wait for next fragment.

            case .text, .binary:
                guard fragmentOpcode == nil else {
                    throw WebSocketCodecError.interleavedDataFrame
                }
                if frame.fin {
                    return try finalizeDataMessage(opcode: frame.opcode, payload: frame.payload)
                } else {
                    fragmentOpcode = frame.opcode
                    fragmentBuffer = frame.payload
                    // Wait for continuation frames.
                }

            default:
                throw WebSocketCodecError.invalidOpcode(frame.opcode.rawValue)
            }
        }
    }

    private struct RawFrame {
        let fin: Bool
        let opcode: WebSocketOpcode
        let payload: Data
    }

    private mutating func decodeOneFrame() throws -> RawFrame? {
        guard buffer.count >= 2 else { return nil }
        let start = buffer.startIndex
        let b0 = buffer[start]
        let b1 = buffer[start + 1]

        let fin = (b0 & 0x80) != 0
        let rsv = b0 & 0x70
        if rsv != 0 {
            throw WebSocketCodecError.reservedBitsSet
        }
        let rawOpcode = b0 & 0x0F
        guard let opcode = WebSocketOpcode(rawValue: rawOpcode) else {
            throw WebSocketCodecError.invalidOpcode(rawOpcode)
        }

        let masked = (b1 & 0x80) != 0
        if requireMasked && !masked {
            throw WebSocketCodecError.unmaskedClientFrame
        }
        if !requireMasked && masked {
            throw WebSocketCodecError.maskedServerFrame
        }

        var cursor = 2
        let len7 = UInt64(b1 & 0x7F)
        let payloadLength: UInt64
        if len7 < 126 {
            payloadLength = len7
        } else if len7 == 126 {
            guard buffer.count >= cursor + 2 else { return nil }
            let hi = UInt64(buffer[start + cursor])
            let lo = UInt64(buffer[start + cursor + 1])
            payloadLength = (hi << 8) | lo
            cursor += 2
        } else {
            guard buffer.count >= cursor + 8 else { return nil }
            if (buffer[start + cursor] & 0x80) != 0 {
                throw WebSocketCodecError.invalidPayloadLengthMSB
            }
            var value: UInt64 = 0
            for i in 0..<8 {
                value = (value << 8) | UInt64(buffer[start + cursor + i])
            }
            payloadLength = value
            cursor += 8
        }

        if opcode.isControl {
            if !fin {
                throw WebSocketCodecError.controlFrameFragmented
            }
            if payloadLength > UInt64(WebSocketCodec.maxControlPayloadBytes) {
                throw WebSocketCodecError.controlFrameTooLarge(Int(min(payloadLength, UInt64(Int.max))))
            }
        }

        if payloadLength > UInt64(maxFrameBytes) {
            throw WebSocketCodecError.frameTooLarge(payloadLength)
        }

        let maskLen = masked ? 4 : 0
        let totalLen = cursor + maskLen + Int(payloadLength)
        guard buffer.count >= totalLen else { return nil }

        var payload: Data
        if masked {
            let m0 = buffer[start + cursor]
            let m1 = buffer[start + cursor + 1]
            let m2 = buffer[start + cursor + 2]
            let m3 = buffer[start + cursor + 3]
            let mask = [m0, m1, m2, m3]
            let payloadStart = start + cursor + 4
            let count = Int(payloadLength)
            var unmasked = [UInt8](repeating: 0, count: count)
            for i in 0..<count {
                unmasked[i] = buffer[payloadStart + i] ^ mask[i & 3]
            }
            payload = Data(unmasked)
        } else {
            let payloadStart = start + cursor
            payload = Data(buffer[payloadStart..<(payloadStart + Int(payloadLength))])
        }

        buffer.removeFirst(totalLen)
        return RawFrame(fin: fin, opcode: opcode, payload: payload)
    }

    private func finalizeDataMessage(opcode: WebSocketOpcode, payload: Data) throws -> WebSocketMessage {
        switch opcode {
        case .text:
            guard let str = decodeStrictUTF8(payload) else {
                throw WebSocketCodecError.invalidUTF8
            }
            return .text(str)
        case .binary:
            return .binary(payload)
        default:
            throw WebSocketCodecError.invalidOpcode(opcode.rawValue)
        }
    }

    private func parseClosePayload(_ payload: Data) throws -> WebSocketMessage {
        if payload.isEmpty {
            return .close(code: nil, reason: "")
        }
        if payload.count == 1 {
            throw WebSocketCodecError.invalidClosePayload
        }
        let s = payload.startIndex
        let code = (UInt16(payload[s]) << 8) | UInt16(payload[s + 1])
        guard WebSocketCloseCode.isValidWireCode(code) else {
            throw WebSocketCodecError.invalidCloseCode(code)
        }
        let reasonData = payload[(s + 2)...]
        guard let reason = decodeStrictUTF8(Data(reasonData)) else {
            throw WebSocketCodecError.invalidUTF8
        }
        return .close(code: code, reason: reason)
    }

    private func decodeStrictUTF8(_ data: Data) -> String? {
        if data.isEmpty { return "" }
        return String(bytes: data, encoding: .utf8)
    }
}

// MARK: - Frame Encoder (RFC 6455 §5)

public enum WebSocketFrameEncoder {
    /// Encodes a single complete RFC 6455 frame. Server-to-client frames are unmasked (`masked: false`);
    /// client-to-server frames (e.g. in tests) pass `masked: true`.
    public static func encode(
        _ message: WebSocketMessage,
        masked: Bool = false,
        maskKey: [UInt8]? = nil
    ) -> Data {
        switch message {
        case .text(let s):
            return encodeRaw(fin: true, opcode: .text, payload: Data(s.utf8), masked: masked, maskKey: maskKey)
        case .binary(let d):
            return encodeRaw(fin: true, opcode: .binary, payload: d, masked: masked, maskKey: maskKey)
        case .ping(let d):
            return encodeRaw(fin: true, opcode: .ping, payload: Data(d.prefix(WebSocketCodec.maxControlPayloadBytes)), masked: masked, maskKey: maskKey)
        case .pong(let d):
            return encodeRaw(fin: true, opcode: .pong, payload: Data(d.prefix(WebSocketCodec.maxControlPayloadBytes)), masked: masked, maskKey: maskKey)
        case .close(let code, let reason):
            var payload = Data()
            if let code {
                payload.append(UInt8((code >> 8) & 0xFF))
                payload.append(UInt8(code & 0xFF))
                let maxReason = WebSocketCodec.maxControlPayloadBytes - 2
                var reasonBytes = Array(reason.utf8)
                if reasonBytes.count > maxReason {
                    // Trim without splitting a multi-byte UTF-8 sequence.
                    var cut = maxReason
                    while cut > 0 && (reasonBytes[cut] & 0xC0) == 0x80 {
                        cut -= 1
                    }
                    reasonBytes = Array(reasonBytes.prefix(cut))
                }
                payload.append(contentsOf: reasonBytes)
            }
            return encodeRaw(fin: true, opcode: .close, payload: payload, masked: masked, maskKey: maskKey)
        }
    }

    /// Low-level encoder for raw/fragmented frames (also useful for protocol tests).
    public static func encodeRaw(
        fin: Bool,
        opcode: WebSocketOpcode,
        payload: Data,
        masked: Bool = false,
        maskKey: [UInt8]? = nil
    ) -> Data {
        var out = Data()
        out.reserveCapacity(14 + payload.count)
        let b0: UInt8 = (fin ? 0x80 : 0x00) | (opcode.rawValue & 0x0F)
        out.append(b0)

        let maskBit: UInt8 = masked ? 0x80 : 0x00
        let count = payload.count
        if count < 126 {
            out.append(maskBit | UInt8(count))
        } else if count <= Int(UInt16.max) {
            out.append(maskBit | 126)
            out.append(UInt8((count >> 8) & 0xFF))
            out.append(UInt8(count & 0xFF))
        } else {
            out.append(maskBit | 127)
            let len64 = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((len64 >> shift) & 0xFF))
            }
        }

        if masked {
            let key: [UInt8]
            if let provided = maskKey, provided.count == 4 {
                key = provided
            } else {
                var rng = SystemRandomNumberGenerator()
                key = [
                    UInt8.random(in: 0...255, using: &rng),
                    UInt8.random(in: 0...255, using: &rng),
                    UInt8.random(in: 0...255, using: &rng),
                    UInt8.random(in: 0...255, using: &rng),
                ]
            }
            out.append(contentsOf: key)
            var maskedBytes = [UInt8](repeating: 0, count: count)
            let raw = Array(payload)
            for i in 0..<count {
                maskedBytes[i] = raw[i] ^ key[i & 3]
            }
            out.append(contentsOf: maskedBytes)
        } else {
            out.append(payload)
        }
        return out
    }
}

// MARK: - Pure Swift SHA-1 (RFC 3174, strictly for RFC 6455 Sec-WebSocket-Accept)

private enum SHA1 {
    static func hash(_ message: [UInt8]) -> [UInt8] {
        var h0: UInt32 = 0x67452301
        var h1: UInt32 = 0xEFCDAB89
        var h2: UInt32 = 0x98BADCFE
        var h3: UInt32 = 0x10325476
        var h4: UInt32 = 0xC3D2E1F0

        var data = message
        let bitLen = UInt64(data.count) * 8
        data.append(0x80)
        while (data.count % 64) != 56 {
            data.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((bitLen >> shift) & 0xFF))
        }

        var w = [UInt32](repeating: 0, count: 80)
        for chunkStart in stride(from: 0, to: data.count, by: 64) {
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] = (UInt32(data[j]) << 24)
                    | (UInt32(data[j + 1]) << 16)
                    | (UInt32(data[j + 2]) << 8)
                    | UInt32(data[j + 3])
            }
            for i in 16..<80 {
                let x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]
                w[i] = (x << 1) | (x >> 31)
            }

            var a = h0, b = h1, c = h2, d = h3, e = h4
            for i in 0..<80 {
                let f: UInt32
                let k: UInt32
                switch i {
                case 0..<20:
                    f = (b & c) | ((~b) & d)
                    k = 0x5A827999
                case 20..<40:
                    f = b ^ c ^ d
                    k = 0x6ED9EBA1
                case 40..<60:
                    f = (b & c) | (b & d) | (c & d)
                    k = 0x8F1BBCDC
                default:
                    f = b ^ c ^ d
                    k = 0xCA62C1D6
                }
                let temp = ((a << 5) | (a >> 27)) &+ f &+ e &+ k &+ w[i]
                e = d
                d = c
                c = (b << 30) | (b >> 2)
                b = a
                a = temp
            }

            h0 = h0 &+ a
            h1 = h1 &+ b
            h2 = h2 &+ c
            h3 = h3 &+ d
            h4 = h4 &+ e
        }

        var digest = [UInt8]()
        digest.reserveCapacity(20)
        for h in [h0, h1, h2, h3, h4] {
            digest.append(UInt8((h >> 24) & 0xFF))
            digest.append(UInt8((h >> 16) & 0xFF))
            digest.append(UInt8((h >> 8) & 0xFF))
            digest.append(UInt8(h & 0xFF))
        }
        return digest
    }
}
