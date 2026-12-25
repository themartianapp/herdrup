import Foundation
import XCTest
@testable import HerdrKit

final class RelativeCalendarDayTests: XCTestCase {
    private var utc: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func testSameWeekdayLastWeekWithinSeven24HourPeriodsIsThisYearNotThisWeek() {
        // Tuesday 2026-12-22 10:00 vs previous Tuesday 2026-12-15 11:00:
        // 6 days 23 hours apart (< 7 * 24h), but 7 calendar days apart (#1405).
        let now = date(2026, 12, 22, 10, 0)
        let lastTuesday = date(2026, 12, 15, 11, 0)
        XCTAssertEqual(RelativeCalendarDay.classify(lastTuesday, relativeTo: now, calendar: utc), .thisYear)
    }

    func testTodayYesterdayThisWeekThisYearAndEarlier() {
        let now = date(2026, 12, 22, 10, 0)
        XCTAssertEqual(RelativeCalendarDay.classify(date(2026, 12, 22, 0, 5), relativeTo: now, calendar: utc), .today)
        XCTAssertEqual(RelativeCalendarDay.classify(date(2026, 12, 21, 23, 55), relativeTo: now, calendar: utc), .yesterday)
        XCTAssertEqual(RelativeCalendarDay.classify(date(2026, 12, 20, 12, 0), relativeTo: now, calendar: utc), .thisWeek)
        XCTAssertEqual(RelativeCalendarDay.classify(date(2026, 12, 16, 0, 1), relativeTo: now, calendar: utc), .thisWeek)
        XCTAssertEqual(RelativeCalendarDay.classify(date(2026, 12, 15, 23, 59), relativeTo: now, calendar: utc), .thisYear)
        XCTAssertEqual(RelativeCalendarDay.classify(date(2025, 12, 31, 23, 59), relativeTo: now, calendar: utc), .earlier)
    }
}
