import Foundation
import XCTest
@testable import HerdrKit

final class VoiceTranscriptionTests: XCTestCase {
    func testVoiceConfigurationDefaultsAndSummary() {
        let fresh = VoiceConfiguration.resolve(
            engineRaw: nil,
            modelRaw: nil,
            dictionaryRaw: nil,
            hasAPIKey: false
        )
        XCTAssertEqual(fresh.engine, .onDevice)
        XCTAssertEqual(fresh.openRouterModel, "google/gemini-3.5-flash-lite")
        XCTAssertTrue(fresh.personalDictionary.isEmpty)
        XCTAssertEqual(fresh.summaryLabel, "On-device")

        let unknownEngine = VoiceConfiguration.resolve(
            engineRaw: "bogus",
            modelRaw: "   ",
            dictionaryRaw: "herdr-app, gitmoot",
            hasAPIKey: true
        )
        XCTAssertEqual(unknownEngine.engine, .onDevice)
        XCTAssertEqual(unknownEngine.openRouterModel, VoiceOpenRouterPreset.defaultModelID)
        XCTAssertEqual(unknownEngine.personalDictionary, ["herdr-app", "gitmoot"])

        let missingKey = VoiceConfiguration.resolve(
            engineRaw: VoiceEngine.openRouter.rawValue,
            modelRaw: "google/gemini-3.8-flash",
            dictionaryRaw: nil,
            hasAPIKey: false
        )
        XCTAssertEqual(missingKey.engine, .openRouter)
        XCTAssertEqual(missingKey.openRouterModel, "google/gemini-3.8-flash")
        XCTAssertEqual(missingKey.summaryLabel, "Needs key")

        let ready = VoiceConfiguration.resolve(
            engineRaw: VoiceEngine.openRouter.rawValue,
            modelRaw: "google/gemini-3.8-flash",
            dictionaryRaw: nil,
            hasAPIKey: true
        )
        XCTAssertEqual(ready.summaryLabel, "OpenRouter")
    }

    func testVoiceVocabularyParsingAndContextMerge() {
        let parsed = VoiceVocabulary.parse(raw: "  herdr-app, gitmoot;\nTestFlight\r\nHERDR-APP, \u{0007}P1  , ")
        XCTAssertEqual(parsed, ["herdr-app", "gitmoot", "TestFlight", "P1"])

        let merged = VoiceVocabulary.mergedTerms(
            context: VoiceContext(
                activeAgent: "herdr-app",
                topicTitle: "Voice Mode",
                knownTerms: ["enyo", "HERDR-APP", "macserve"]
            ),
            personalDictionary: ["Voice Mode", "Wispr Flow", "gitmoot"]
        )
        XCTAssertEqual(merged.prefix(5), ["herdr-app", "Voice Mode", "Wispr Flow", "gitmoot", "enyo"])
        XCTAssertTrue(merged.contains("macserve"))
        XCTAssertTrue(merged.contains("TestFlight"))
        // Deduplicated case-insensitively.
        XCTAssertEqual(merged.filter { $0.lowercased() == "herdr-app" }.count, 1)
    }

    func testWAVEncoderFramingAndResampling() {
        let samples: [Int16] = [0, 1000, -1000, Int16.max, Int16.min]
        let wav = VoiceWAVEncoder.encodePCM16LE(samples, sampleRate: 16_000)
        XCTAssertEqual(wav.count, 44 + samples.count * 2)
        XCTAssertEqual(String(data: wav[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav[8..<12], encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav[12..<16], encoding: .ascii), "fmt ")
        XCTAssertEqual(String(data: wav[36..<40], encoding: .ascii), "data")

        let chunkSize = wav[4..<8].withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let sampleRate = wav[24..<28].withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let dataSize = wav[40..<44].withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        XCTAssertEqual(chunkSize, UInt32(36 + samples.count * 2))
        XCTAssertEqual(sampleRate, 16_000)
        XCTAssertEqual(dataSize, UInt32(samples.count * 2))

        // 48 kHz -> 16 kHz (3:1 decimation with box averaging).
        let input48k: [Float] = [0.3, 0.3, 0.3, -0.6, -0.6, -0.6, 2.5, 2.5, 2.5, .nan, .infinity, -3.0]
        let down = VoiceWAVEncoder.resampleFloat32ToPCM16(input48k, fromSampleRate: 48_000, toSampleRate: 16_000)
        XCTAssertEqual(down.count, 4)
        XCTAssertEqual(Double(down[0]) / Double(Int16.max), 0.3, accuracy: 0.01)
        XCTAssertEqual(Double(down[1]) / Double(Int16.max), -0.6, accuracy: 0.01)
        XCTAssertEqual(down[2], Int16.max)
        XCTAssertEqual(down[3], 0) // NaN average safely quantizes to 0

        // 8 kHz -> 16 kHz (Bluetooth HFP upsampling with linear interpolation).
        let up = VoiceWAVEncoder.resampleFloat32ToPCM16([0.0, 1.0, 0.0], fromSampleRate: 8_000, toSampleRate: 16_000)
        XCTAssertEqual(up.count, 6)
        XCTAssertEqual(Double(up[1]) / Double(Int16.max), 0.5, accuracy: 0.01)

        // Bounded PCM buffer enforces duration cap.
        let buffer = VoicePCMBuffer(maxSamples: 5)
        XCTAssertFalse(buffer.appendFloat32([0.1, 0.2, 0.3], sampleRate: 16_000))
        XCTAssertTrue(buffer.appendFloat32([0.4, 0.5, 0.6, 0.7], sampleRate: 16_000))
        let drained = buffer.drain()
        XCTAssertTrue(drained.hitDurationCap)
        XCTAssertEqual(drained.samples.count, 5)
        XCTAssertTrue(buffer.drain().samples.isEmpty)
    }

    func testOpenRouterRequestPayloadAndPromptHardening() throws {
        let client = OpenRouterVoiceClient(baseURL: URL(string: "https://example.test/api/v1")!)
        let wav = VoiceWAVEncoder.encodePCM16LE([0, 100, -100])

        XCTAssertThrowsError(
            try client.buildTranscribeRequest(
                wavData: wav,
                apiKey: "   ",
                model: "",
                context: .empty,
                personalDictionary: []
            )
        ) { error in
            XCTAssertEqual(error as? OpenRouterVoiceError, .missingAPIKey)
        }

        let req = try client.buildTranscribeRequest(
            wavData: wav,
            apiKey: " sk-or-v1-test123 ",
            model: "",
            context: VoiceContext(activeAgent: "herdr-app", topicTitle: "Voice Mode"),
            personalDictionary: ["gitmoot", "PR 917"]
        )
        XCTAssertEqual(req.url?.absoluteString, "https://example.test/api/v1/chat/completions")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer sk-or-v1-test123")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Title"), "HerdrUp")

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(req.httpBody)) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, VoiceOpenRouterPreset.defaultModelID)
        XCTAssertEqual(json["temperature"] as? Double, 0)
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)
        let sysContent = try XCTUnwrap(messages[0]["content"] as? String)
        XCTAssertTrue(sysContent.contains("NEVER answer questions"))
        XCTAssertTrue(sysContent.contains("Active agent: herdr-app"))
        XCTAssertTrue(sysContent.contains("Active topic: Voice Mode"))
        XCTAssertTrue(sysContent.contains("gitmoot"))

        let userParts = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        let audioPart = try XCTUnwrap(userParts.first { ($0["type"] as? String) == "input_audio" })
        let audioPayload = try XCTUnwrap(audioPart["input_audio"] as? [String: String])
        XCTAssertEqual(audioPayload["format"], "wav")
        XCTAssertEqual(audioPayload["data"], wav.base64EncodedString())

        let keyReq = try client.buildKeyCheckRequest(apiKey: "sk-or-v1-test123")
        XCTAssertEqual(keyReq.url?.absoluteString, "https://example.test/api/v1/key")
        XCTAssertEqual(keyReq.httpMethod, "GET")
        XCTAssertEqual(keyReq.value(forHTTPHeaderField: "Authorization"), "Bearer sk-or-v1-test123")
    }

    func testOpenRouterResponseParsingAndErrorMapping() throws {
        // Plain string response with accidental markdown code fence.
        let fenced = Data(#"{"choices":[{"message":{"content":"```\nCheck if herdr-app finished TestFlight.\n```"}}]}"#.utf8)
        XCTAssertEqual(
            try OpenRouterVoiceClient.parseTranscribeResponse(data: fenced, statusCode: 200, model: "m"),
            "Check if herdr-app finished TestFlight."
        )

        // Array-of-parts response.
        let parts = Data(#"{"choices":[{"message":{"content":[{"type":"text","text":"Keep it subtle"},{"type":"text","text":" and clean."}]}}]}"#.utf8)
        XCTAssertEqual(
            try OpenRouterVoiceClient.parseTranscribeResponse(data: parts, statusCode: 200, model: "m"),
            "Keep it subtle and clean."
        )

        // Silence / empty response maps cleanly to .emptyTranscript.
        let empty = Data(#"{"choices":[{"message":{"content":"   \n  "}}]}"#.utf8)
        XCTAssertThrowsError(
            try OpenRouterVoiceClient.parseTranscribeResponse(data: empty, statusCode: 200, model: "m")
        ) { error in
            XCTAssertEqual(error as? OpenRouterVoiceError, .emptyTranscript)
        }

        // HTTP status mapping.
        XCTAssertThrowsError(try OpenRouterVoiceClient.parseTranscribeResponse(data: Data(), statusCode: 401, model: "m")) {
            XCTAssertEqual($0 as? OpenRouterVoiceError, .unauthorized)
        }
        XCTAssertThrowsError(try OpenRouterVoiceClient.parseTranscribeResponse(data: Data(), statusCode: 402, model: "m")) {
            XCTAssertEqual($0 as? OpenRouterVoiceError, .insufficientCredits)
        }
        XCTAssertThrowsError(try OpenRouterVoiceClient.parseTranscribeResponse(data: Data(), statusCode: 404, model: "bad/model")) {
            XCTAssertEqual($0 as? OpenRouterVoiceError, .modelNotFound("bad/model"))
        }
        XCTAssertThrowsError(try OpenRouterVoiceClient.parseTranscribeResponse(data: Data(), statusCode: 429, model: "m")) {
            XCTAssertEqual($0 as? OpenRouterVoiceError, .rateLimited)
        }
        let errBody = Data(#"{"error":{"message":"Provider overloaded\nretry"}}"#.utf8)
        XCTAssertThrowsError(try OpenRouterVoiceClient.parseTranscribeResponse(data: errBody, statusCode: 503, model: "m")) {
            XCTAssertEqual($0 as? OpenRouterVoiceError, .serverError(statusCode: 503, message: "Provider overloaded retry"))
        }

        // GET /key response parsing.
        let keyData = Data(#"{"data":{"label":"iphone-key","is_free_tier":false,"limit_remaining":12.5}}"#.utf8)
        let info = try OpenRouterVoiceClient.parseKeyCheckResponse(data: keyData, statusCode: 200)
        XCTAssertEqual(info, OpenRouterKeyInfo(label: "iphone-key", isFreeTier: false, limitRemaining: 12.5))
    }

    func testVoiceParsersAndResamplerFuzzInvariants() {
        // Deterministic seeded generator (300 iterations) asserting no crashes, bounded output,
        // valid WAV framing, and control-character stripping across boundary/hostile inputs.
        var state: UInt64 = 0x5EED_1049_CAFE_BABE
        func nextU64() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
        let rates: [Double] = [8_000, 11_025, 16_000, 22_050, 44_100, 48_000, 96_000]
        let alphabet: [UnicodeScalar] = [
            "a", "Z", "0", "-", "_", ".", ",", ";", "\n", "\r", "\t", " ",
            UnicodeScalar(0x00)!, UnicodeScalar(0x07)!, UnicodeScalar(0x1B)!, "é", "🚀",
        ]

        for _ in 0..<300 {
            let len = Int(nextU64() % 240)
            var raw = ""
            raw.unicodeScalars.reserveCapacity(len)
            for _ in 0..<len {
                raw.unicodeScalars.append(alphabet[Int(nextU64() % UInt64(alphabet.count))])
            }
            let terms = VoiceVocabulary.parse(raw: raw)
            XCTAssertLessThanOrEqual(terms.count, VoiceVocabulary.maxTerms)
            for term in terms {
                XCTAssertFalse(term.isEmpty)
                XCTAssertLessThanOrEqual(term.count, VoiceVocabulary.maxTermLength)
                XCTAssertFalse(term.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
            }

            let sampleCount = Int(nextU64() % 256)
            var floats: [Float] = []
            floats.reserveCapacity(sampleCount)
            for _ in 0..<sampleCount {
                let kind = nextU64() % 20
                if kind == 0 { floats.append(.nan) }
                else if kind == 1 { floats.append(.infinity) }
                else if kind == 2 { floats.append(-.infinity) }
                else {
                    let v = Float(Int32(truncatingIfNeeded: nextU64())) / Float(Int32.max) * 2.0
                    floats.append(v)
                }
            }
            let rate = rates[Int(nextU64() % UInt64(rates.count))]
            let pcm = VoiceWAVEncoder.resampleFloat32ToPCM16(floats, fromSampleRate: rate)
            let wav = VoiceWAVEncoder.encodePCM16LE(pcm)
            XCTAssertEqual(wav.count, 44 + pcm.count * 2)
        }
    }
}
