import XCTest
@testable import HerdrKit

/// One-off, not for merging: state as the released app, #1553 and #1583 save it, each with an
/// unanswered push of a setting, a machine and a prompt, loads and syncs.
@MainActor
final class ZZLoadTests: XCTestCase {
    private let id = UUID(uuidString: "11111111-0000-4000-8000-00000000000a")!
    private let key = SyncVoiceSettingKey.engine

    override func setUp() async throws { AccountServiceStub.reset() }
    override func tearDown() async throws { AccountServiceStub.reset() }

    func testStateOfEachEarlierVersionLoadsAndSyncs() async throws {
        let lower = id.uuidString.lowercased()
        let setting = #"{"collection":"settings","id":"\#(key)","body":{"value":"openrouter"}}"#
        let host = #"{"collection":"hosts","id":"\#(lower)","body":{"nickname":"pi","host":"pi.local","username":"jerry","auth_kind":"key"}}"#
        let prompt = #"{"collection":"prompts","id":"\#(lower)","body":{"text":"status?","order":0}}"#
        let common = #""since":0,"items":[],"pending":[\#(host),\#(prompt),\#(setting)]"#
        let send = #""id":"6F1D2C3B-0A4E-4C55-9F61-2B7D8E9A0C11","baseRev":0,"notAfter":1800000120000"#
        let states = [
            "released": "{\(common)}",
            "1553": #"{\#(common),"agreedSettings":{"\#(key)":{}},"settingSends":[{\#(send),"key":"\#(key)","value":"openrouter"}]}"#,
            "1583": #"{\#(common),"agreedSettings":{"\#(key)":{}},"landedMachines":{"\#(lower)":3},"itemSends":[{\#(send),"change":\#(host)},{\#(send),"change":\#(setting)}]}"#,
        ]
        for (name, json) in states {
            let state = try JSONDecoder().decode(SyncState.self, from: Data(json.utf8))
            XCTAssertEqual(state.pending.count, 3, name)
            XCTAssertEqual(state.itemSends?.count, name == "1583" ? 2 : nil, name)
            XCTAssertNil(state.landedPrompts, name)
            let service = FakeSyncService()
            AccountServiceStub.handler = { service.handle($0) }
            let store = FakeLocalStore(
                machines: [LocalMachine(id: id, address: "pi.local", username: "jerry", nickname: "pi", authKind: .key)],
                keys: [id], settings: [key: .string("openrouter")])
            store.setPrompts([LocalPrompt(id: id, title: "", text: "status?")])
            let states = InMemorySyncStateStore(state: state)
            _ = try await AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store,
                                           syncedSettingKeys: [key]).run()
            XCTAssertEqual(service.body("prompts", lower)?["text"] as? String, "status?", name)
            XCTAssertEqual(service.body("hosts", lower)?["nickname"] as? String, "pi", name)
            XCTAssertEqual(service.body("settings", key)?["value"] as? String, "openrouter", name)
            XCTAssertEqual(try states.loadSyncState()?.pending, [], name)
        }
    }
}
