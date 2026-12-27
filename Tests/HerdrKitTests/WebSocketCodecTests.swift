import Foundation
import Testing
@testable import HerdrKit

@Suite("WebSocket RFC 6455 Codec")
struct WebSocketCodecTests {

    // MARK: - Handshake

    @Test("RFC 6455 section 1.3 accept key test vector")
    func rfc6455AcceptKeyVector() {
        let accept = WebSocketHandshake.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ==")
        #expect(accept == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }

    @Test("Valid client upgrade handshake parses key and subprotocols")
    func validClientHandshake() {
        let headers: [(String, String)] = [
            ("Host", "127.0.0.1:51234"),
            ("Upgrade", "websocket"),
            ("Connection", "keep-alive, Upgrade"),
            ("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="),
            ("Sec-WebSocket-Version", "13"),
            ("Sec-WebSocket-Protocol", "vite-hmr, custom-v1"),
        ]
        #expect(WebSocketHandshake.isUpgradeRequest(method: "GET", headers: headers))
        let result = WebSocketHandshake.parseClientRequest(method: "GET", headers: headers)
        #expect(result == .success(WebSocketHandshake.ClientRequest(
            key: "dGhlIHNhbXBsZSBub25jZQ==",
            subprotocols: ["vite-hmr", "custom-v1"]
        )))

        let response = WebSocketHandshake.buildServerResponse(
            acceptKey: "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
            protocolName: "vite-hmr",
            extraHeaders: [("X-Custom", "ok"), ("Connection", "evil")]
        )
        let text = String(decoding: response, as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 101 Switching Protocols\r\n"))
        #expect(text.contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"))
        #expect(text.contains("Sec-WebSocket-Protocol: vite-hmr\r\n"))
        #expect(text.contains("X-Custom: ok\r\n"))
        #expect(text.contains("Referrer-Policy: no-referrer\r\n"))
        #expect(!text.contains("Connection: evil"))
    }

    @Test("Invalid handshake requests are rejected with exact errors")
    func invalidClientHandshakes() {
        let base: [(String, String)] = [
            ("Upgrade", "websocket"),
            ("Connection", "Upgrade"),
            ("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="),
            ("Sec-WebSocket-Version", "13"),
        ]
        #expect(WebSocketHandshake.parseClientRequest(method: "POST", headers: base) == .failure(.invalidMethod))
        #expect(WebSocketHandshake.parseClientRequest(method: "GET", headers: [
            ("Upgrade", "websocket"),
            ("Connection", "Upgrade"),
            ("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="),
            ("Sec-WebSocket-Version", "12"),
        ]) == .failure(.unsupportedVersion("12")))
        #expect(WebSocketHandshake.parseClientRequest(method: "GET", headers: [
            ("Upgrade", "websocket"),
            ("Connection", "Upgrade"),
            ("Sec-WebSocket-Key", "c2hvcnQ="), // 5 bytes, not 16
            ("Sec-WebSocket-Version", "13"),
        ]) == .failure(.invalidKey))
    }

    // MARK: - Masking

    @Test("Masked client frames decode cleanly across 7-bit, 16-bit, and 64-bit lengths")
    func maskedClientFramesDecode() throws {
        var decoder = WebSocketFrameDecoder(requireMasked: true)

        // 7-bit length (< 126)
        let small = WebSocketFrameEncoder.encode(.text("hello hmr"), masked: true, maskKey: [0x37, 0xFA, 0x21, 0x3D])
        decoder.append(small)
        #expect(try decoder.nextMessage() == .text("hello hmr"))

        // 16-bit extended length (126..65535)
        let mediumPayload = Data(repeating: 0x42, count: 1024)
        let medium = WebSocketFrameEncoder.encode(.binary(mediumPayload), masked: true, maskKey: [0x11, 0x22, 0x33, 0x44])
        decoder.append(medium)
        #expect(try decoder.nextMessage() == .binary(mediumPayload))

        // 64-bit extended length (> 65535)
        let largePayload = Data((0..<70_000).map { UInt8($0 & 0xFF) })
        let large = WebSocketFrameEncoder.encode(.binary(largePayload), masked: true, maskKey: [0xDE, 0xAD, 0xBE, 0xEF])
        decoder.append(large)
        #expect(try decoder.nextMessage() == .binary(largePayload))
        #expect(try decoder.nextMessage() == nil)
    }

    @Test("Unmasked client frame is rejected when requireMasked is true")
    func unmaskedClientFrameRejected() {
        var decoder = WebSocketFrameDecoder(requireMasked: true)
        let unmasked = WebSocketFrameEncoder.encode(.text("nope"), masked: false)
        decoder.append(unmasked)
        #expect(throws: WebSocketCodecError.unmaskedClientFrame) {
            _ = try decoder.nextMessage()
        }
        #expect(WebSocketCodecError.unmaskedClientFrame.closeCode == WebSocketCloseCode.protocolError)
    }

    @Test("Masked server frame is rejected when requireMasked is false")
    func maskedServerFrameRejected() {
        var decoder = WebSocketFrameDecoder(requireMasked: false)
        let masked = WebSocketFrameEncoder.encode(.text("nope"), masked: true, maskKey: [1, 2, 3, 4])
        decoder.append(masked)
        #expect(throws: WebSocketCodecError.maskedServerFrame) {
            _ = try decoder.nextMessage()
        }
    }

    // MARK: - Fragmentation & Interleaved Control Frames

    @Test("Fragmented UTF-8 text message with interleaved ping reassembles cleanly")
    func fragmentedMessageWithInterleavedPing() throws {
        var decoder = WebSocketFrameDecoder(requireMasked: true)
        // Split a 4-byte UTF-8 emoji across two fragments to verify UTF-8 is validated only after reassembly.
        let full = Array("hi 🚀 ok".utf8)
        let splitAt = 5 // inside the 4-byte emoji sequence
        let part1 = Data(full[..<splitAt])
        let part2 = Data(full[splitAt...])

        let f1 = WebSocketFrameEncoder.encodeRaw(fin: false, opcode: .text, payload: part1, masked: true, maskKey: [1, 2, 3, 4])
        let ping = WebSocketFrameEncoder.encode(.ping(Data("keepalive".utf8)), masked: true, maskKey: [5, 6, 7, 8])
        let f2 = WebSocketFrameEncoder.encodeRaw(fin: true, opcode: .continuation, payload: part2, masked: true, maskKey: [9, 10, 11, 12])

        // Feed byte-by-byte to exercise incremental buffering.
        var combined = Data()
        combined.append(f1)
        combined.append(ping)
        combined.append(f2)

        var messages: [WebSocketMessage] = []
        for byte in combined {
            decoder.append(Data([byte]))
            while let msg = try decoder.nextMessage() {
                messages.append(msg)
            }
        }
        #expect(messages == [
            .ping(Data("keepalive".utf8)),
            .text("hi 🚀 ok"),
        ])
    }

    @Test("Unexpected continuation and interleaved data frames fail with protocol error")
    func invalidFragmentSequences() {
        var d1 = WebSocketFrameDecoder(requireMasked: true)
        d1.append(WebSocketFrameEncoder.encodeRaw(fin: true, opcode: .continuation, payload: Data("x".utf8), masked: true, maskKey: [1, 2, 3, 4]))
        #expect(throws: WebSocketCodecError.unexpectedContinuation) {
            _ = try d1.nextMessage()
        }

        var d2 = WebSocketFrameDecoder(requireMasked: true)
        d2.append(WebSocketFrameEncoder.encodeRaw(fin: false, opcode: .text, payload: Data("a".utf8), masked: true, maskKey: [1, 2, 3, 4]))
        d2.append(WebSocketFrameEncoder.encodeRaw(fin: true, opcode: .binary, payload: Data("b".utf8), masked: true, maskKey: [1, 2, 3, 4]))
        #expect(throws: WebSocketCodecError.interleavedDataFrame) {
            _ = try d2.nextMessage()
        }
    }

    // MARK: - Oversized Frames (4 MiB limit from SITE-API.md)

    @Test("Single frame exceeding 4 MiB is rejected from header immediately with 1009")
    func oversizedSingleFrameRejectedFromHeader() {
        var decoder = WebSocketFrameDecoder(requireMasked: true, maxFrameBytes: WebSocketCodec.maxFrameBytes)
        let overLimit = UInt64(WebSocketCodec.maxFrameBytes + 1)
        var header = Data([0x82, 0xFF]) // FIN=1, binary, MASK=1, len=127
        for shift in stride(from: 56, through: 0, by: -8) {
            header.append(UInt8((overLimit >> shift) & 0xFF))
        }
        decoder.append(header)
        #expect(throws: WebSocketCodecError.frameTooLarge(overLimit)) {
            _ = try decoder.nextMessage()
        }
        #expect(WebSocketCodecError.frameTooLarge(overLimit).closeCode == WebSocketCloseCode.messageTooBig)
    }

    @Test("Fragmented message exceeding maxFrameBytes is rejected with 1009")
    func oversizedFragmentedMessageRejected() {
        var decoder = WebSocketFrameDecoder(requireMasked: true, maxFrameBytes: 100)
        let f1 = WebSocketFrameEncoder.encodeRaw(fin: false, opcode: .binary, payload: Data(repeating: 1, count: 60), masked: true, maskKey: [1, 2, 3, 4])
        let f2 = WebSocketFrameEncoder.encodeRaw(fin: true, opcode: .continuation, payload: Data(repeating: 2, count: 41), masked: true, maskKey: [1, 2, 3, 4])
        decoder.append(f1)
        decoder.append(f2)
        #expect(throws: WebSocketCodecError.frameTooLarge(101)) {
            _ = try decoder.nextMessage()
        }
    }

    // MARK: - Invalid Opcodes, Reserved Bits & Control Frame Rules

    @Test("Invalid opcodes, RSV bits, fragmented control frames, and >125B control frames fail")
    func invalidOpcodesAndControlViolations() {
        for badOpcode: UInt8 in [0x3, 0x4, 0x7, 0xB, 0xF] {
            var d = WebSocketFrameDecoder(requireMasked: true)
            d.append(Data([0x80 | badOpcode, 0x80, 0, 0, 0, 0]))
            #expect(throws: WebSocketCodecError.invalidOpcode(badOpcode)) {
                _ = try d.nextMessage()
            }
        }

        // RSV1 set
        var dRsv = WebSocketFrameDecoder(requireMasked: true)
        dRsv.append(Data([0xC1, 0x80, 0, 0, 0, 0]))
        #expect(throws: WebSocketCodecError.reservedBitsSet) {
            _ = try dRsv.nextMessage()
        }

        // Fragmented ping (FIN=0)
        var dFragPing = WebSocketFrameDecoder(requireMasked: true)
        dFragPing.append(WebSocketFrameEncoder.encodeRaw(fin: false, opcode: .ping, payload: Data(), masked: true, maskKey: [1, 2, 3, 4]))
        #expect(throws: WebSocketCodecError.controlFrameFragmented) {
            _ = try dFragPing.nextMessage()
        }

        // Control frame > 125 bytes
        var dBigPing = WebSocketFrameDecoder(requireMasked: true)
        dBigPing.append(WebSocketFrameEncoder.encodeRaw(fin: true, opcode: .ping, payload: Data(repeating: 0x61, count: 126), masked: true, maskKey: [1, 2, 3, 4]))
        #expect(throws: WebSocketCodecError.controlFrameTooLarge(126)) {
            _ = try dBigPing.nextMessage()
        }
    }

    // MARK: - Close Codes & UTF-8

    @Test("Close frames validate wire codes, 1-byte payload, and UTF-8 reason")
    func closeCodeValidation() throws {
        // Empty close frame -> nil code
        var dEmpty = WebSocketFrameDecoder(requireMasked: true)
        dEmpty.append(WebSocketFrameEncoder.encode(.close(code: nil, reason: ""), masked: true, maskKey: [1, 2, 3, 4]))
        #expect(try dEmpty.nextMessage() == .close(code: nil, reason: ""))

        // Valid close codes
        for code: UInt16 in [1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 3000, 4000, 4999] {
            var d = WebSocketFrameDecoder(requireMasked: true)
            d.append(WebSocketFrameEncoder.encode(.close(code: code, reason: "bye"), masked: true, maskKey: [1, 2, 3, 4]))
            #expect(try d.nextMessage() == .close(code: code, reason: "bye"))
        }

        // Forbidden wire close codes
        for badCode: UInt16 in [0, 999, 1004, 1005, 1006, 1015, 2999, 5000] {
            var d = WebSocketFrameDecoder(requireMasked: true)
            d.append(WebSocketFrameEncoder.encode(.close(code: badCode, reason: ""), masked: true, maskKey: [1, 2, 3, 4]))
            #expect(throws: WebSocketCodecError.invalidCloseCode(badCode)) {
                _ = try d.nextMessage()
            }
        }

        // 1-byte close payload is illegal
        var dOneByte = WebSocketFrameDecoder(requireMasked: true)
        dOneByte.append(WebSocketFrameEncoder.encodeRaw(fin: true, opcode: .close, payload: Data([0x03]), masked: true, maskKey: [1, 2, 3, 4]))
        #expect(throws: WebSocketCodecError.invalidClosePayload) {
            _ = try dOneByte.nextMessage()
        }

        // Invalid UTF-8 in text frame -> 1007
        var dBadUTF8 = WebSocketFrameDecoder(requireMasked: true)
        dBadUTF8.append(WebSocketFrameEncoder.encodeRaw(fin: true, opcode: .text, payload: Data([0xFF, 0xFE]), masked: true, maskKey: [1, 2, 3, 4]))
        #expect(throws: WebSocketCodecError.invalidUTF8) {
            _ = try dBadUTF8.nextMessage()
        }
        #expect(WebSocketCodecError.invalidUTF8.closeCode == WebSocketCloseCode.invalidPayload)
    }

    @Test("Server upgrade response drops invalid/CRLF headers and emits frame-ancestors none")
    func serverResponseRejectsHeaderBypassAndEnforcesFrameAncestors() {
        let raw = WebSocketHandshake.buildServerResponse(
            acceptKey: "dGhlIHNhbXBsZSBub25jZQ==",
            extraHeaders: [
                ("Sec-WebSocket-Accept\r", "evil"),
                ("Transfer-Encoding\n", "chunked"),
                ("X-Inject", "ok\r\nX-Evil: 1"),
                ("X-Nul", "a\0b"),
                ("Content-Security-Policy", "default-src 'self', frame-ancestors *"),
                ("X-Safe", "yes"),
            ]
        )
        let text = String(decoding: raw, as: UTF8.self)
        #expect(!text.contains("evil"))
        #expect(!text.lowercased().contains("transfer-encoding"))
        #expect(!text.contains("X-Evil"))
        #expect(!text.contains("X-Nul"))
        #expect(text.contains("X-Safe: yes\r\n"))
        #expect(text.contains("Content-Security-Policy: default-src 'self'\r\n"))
        #expect(text.contains("Content-Security-Policy: frame-ancestors 'none'\r\n"))
    }
}
