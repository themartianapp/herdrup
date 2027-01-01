import HerdrKit
import XCTest
@testable import Herdr

/// What draws around the Gram feed's rows (`GramFeedEntry.entries`): the separator names a day,
/// so only a new day draws one, while an hour's silence still breaks a sender group.
final class GramFeedEntryTests: XCTestCase {
    private func message(_ id: String, hour: Int, minute: Int = 0, day: Int = 7) throws -> GramMessage {
        let date = try XCTUnwrap(Calendar.current.date(from: DateComponents(
            year: 2024, month: 8, day: day, hour: hour, minute: minute)))
        return GramMessage(id: id, direction: .agentToOwner, from: "vetrina", text: id,
                           createdUnixMs: UInt64(date.timeIntervalSince1970 * 1000), readByOwner: true)
    }

    func testAnHoursGapBreaksTheGroupWithoutASeparator() throws {
        let entries = GramFeedEntry.entries(oldestFirst: [
            try message("first", hour: 9),
            try message("second", hour: 9, minute: 5),
            try message("later", hour: 12),
            try message("next-day", hour: 8, day: 8),
        ])
        XCTAssertEqual(entries.map { $0.separator != nil }, [true, false, false, true])
        XCTAssertEqual(entries.map(\.startsGroup), [true, false, true, true])
        XCTAssertEqual(entries.map(\.endsGroup), [false, true, true, true])
    }
}
