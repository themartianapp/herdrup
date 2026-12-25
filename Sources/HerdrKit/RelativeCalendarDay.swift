import Foundation

/// Calendar-day bucket for formatting message and chat timestamps relative to `now`.
/// Uses calendar days (`startOfDay`) rather than 24-hour intervals so a message from the same
/// weekday last week (7 calendar days ago, even if fewer than 7 × 24 hours ago) is classified as
/// `.thisYear` instead of `.thisWeek` (#1405).
public enum RelativeCalendarDay: Equatable, Sendable {
    case today
    case yesterday
    case thisWeek
    case thisYear
    case earlier

    public static func classify(_ date: Date, relativeTo now: Date, calendar: Calendar = .current) -> RelativeCalendarDay {
        if calendar.isDate(date, inSameDayAs: now) { return .today }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return .yesterday }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                           to: calendar.startOfDay(for: now)).day ?? .max
        if (2..<7).contains(days) { return .thisWeek }
        return calendar.isDate(date, equalTo: now, toGranularity: .year) ? .thisYear : .earlier
    }
}
