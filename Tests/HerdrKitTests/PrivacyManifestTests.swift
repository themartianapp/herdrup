import Foundation
import XCTest

/// The app's privacy manifest against what the account service keeps for a signed-in person
/// (AccountService/DESIGN.md §7.2, herdrup#701).
final class PrivacyManifestTests: XCTestCase {
    private struct Manifest: Decodable {
        struct Entry: Decodable {
            let type: String
            let linked: Bool
            let tracking: Bool
            let purposes: [String]

            enum CodingKeys: String, CodingKey {
                case type = "NSPrivacyCollectedDataType"
                case linked = "NSPrivacyCollectedDataTypeLinked"
                case tracking = "NSPrivacyCollectedDataTypeTracking"
                case purposes = "NSPrivacyCollectedDataTypePurposes"
            }
        }

        let collected: [Entry]

        enum CodingKeys: String, CodingKey {
            case collected = "NSPrivacyCollectedDataTypes"
        }
    }

    func testAppManifestDeclaresWhatAnAccountKeeps() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("PrivacyManifests/Herdr/PrivacyInfo.xcprivacy")
        let collected = try PropertyListDecoder().decode(Manifest.self, from: Data(contentsOf: url)).collected

        // One entry per data type: a second one with another answer would contradict the first.
        for (type, entries) in Dictionary(grouping: collected, by: \.type) {
            XCTAssertEqual(entries.count, 1, "\(type) is declared more than once")
        }
        for type in ["UserID", "DeviceID", "OtherUserContent"] {
            let entry = collected.first { $0.type == "NSPrivacyCollectedDataType" + type }
            XCTAssertEqual(entry?.linked, true, "\(type) must be declared as linked to the user")
            XCTAssertEqual(entry?.tracking, false, "\(type) is not used for tracking")
            XCTAssertEqual(entry?.purposes.contains("NSPrivacyCollectedDataTypePurposeAppFunctionality"), true,
                           "\(type) is kept for App Functionality")
            if type == "DeviceID" {
                XCTAssertEqual(entry?.purposes.contains("NSPrivacyCollectedDataTypePurposeAnalytics"), true,
                               "the anonymous install count shares the Device ID entry")
            }
        }
        let device = collected.first { $0.type == "NSPrivacyCollectedDataTypeDeviceID" }
        XCTAssertEqual(device?.purposes.contains("NSPrivacyCollectedDataTypePurposeAnalytics"), true,
                       "the usage count's random install id is a DeviceID kept for Analytics")
    }
}
