import Foundation
import Testing

struct TimeOffTrackerTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }()

    private func date(_ month: Int, _ day: Int, hour: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }

    private func tracker(since: String? = "2026-01-01", target: Int = 18) throws -> TimeOffTracker {
        try TimeOffTracker(since: since, targetDaysPerYear: target, now: date(7, 3, hour: 23), calendar: calendar)
    }

    private func event(_ title: String, _ start: Date, _ end: Date) -> TimeOffEvent {
        TimeOffEvent(title: title, isAllDay: true, start: start, end: end)!
    }

    @Test func localTodayAndBudget() throws {
        let today = try tracker(since: nil)
        #expect(today.startDate == date(7, 3))
        #expect(today.budgetDays == 0)
        #expect(try tracker().budgetDays == 9)
        #expect(try tracker(target: 15).budgetDays == 7)
        #expect(try tracker(since: "2026-12-25").budgetDays == 0)
    }

    @Test func invalidInput() {
        for since in ["2026-02-29", "2026-2-01", "not a date"] {
            #expect(throws: TimeOffTracker.InputError.invalidDate) { try tracker(since: since) }
        }
        #expect(throws: TimeOffTracker.InputError.invalidTarget) { try tracker(target: -1) }
        #expect(throws: TimeOffTracker.InputError.invalidTarget) { try tracker(since: "2020-01-01", target: .max) }
    }

    @Test func filtersEvents() {
        let start = date(1, 6)
        let end = date(1, 7)
        #expect(TimeOffEvent(title: "Time Off", isAllDay: false, start: start, end: end) == nil)
        #expect(TimeOffEvent(title: "Meeting", isAllDay: true, start: start, end: end) == nil)
        #expect(TimeOffEvent(title: "Time Office", isAllDay: true, start: start, end: end) == nil)
        #expect(TimeOffEvent(title: nil, isAllDay: true, start: start, end: end) == nil)
        #expect(TimeOffEvent(title: "Time Off", isAllDay: true, start: end, end: start) == nil)
    }

    @Test func nestedAndSameStartRangesKeepBothEnds() throws {
        let vacation = event("Time Off: Trip", date(1, 6), date(1, 15))
        let nested = event("Sick Leave", date(1, 7), date(1, 9))
        let holiday = event("Company Holiday: Celebration", date(1, 6), date(1, 7))
        for events in [[nested, vacation, holiday], [holiday, nested, vacation]] {
            let ranges = try tracker().ranges { _, _ in events }
            #expect(ranges.count == 1)
            let range = try #require(ranges.first)
            #expect(range.start == date(1, 6))
            #expect(range.end == date(1, 14))
            #expect(range.totalDays == 9)
            #expect(range.usedDays == 7)
            #expect(range.name == "Trip")
        }
    }

    @Test func partialOverlapAndAdjacentHoliday() throws {
        let ranges = try tracker().ranges { _, _ in
            [
                event("Company Holiday: Holiday", date(1, 13), date(1, 14)),
                event("Sick Leave", date(1, 8), date(1, 13)),
                event("Time Off", date(1, 6), date(1, 9)),
            ]
        }
        #expect(ranges.count == 1)
        let range = try #require(ranges.first)
        #expect(range.totalDays == 8)
        #expect(range.usedDays == 5)
        #expect(range.end == date(1, 13))
    }

    @Test func singleDaysAndColor() throws {
        let ranges = try tracker().ranges { _, _ in
            [
                event("Time Off", date(1, 8), date(1, 9) - 1),
                event("Company Holiday: Founders Day", date(1, 6), date(1, 7)),
            ]
        }
        try #require(ranges.count == 2)
        #expect(ranges.map(\.totalDays) == [1, 1])
        #expect(ranges.map(\.usedDays) == [0, 1])
        let plain = ranges[0].formatted(color: false)
        #expect(plain.hasPrefix("[ 0/ 1]  "))
        #expect(plain.hasSuffix(": Founders Day"))
        #expect(!plain.contains("\u{1B}"))
        #expect(ranges[0].formatted(color: true) == "\u{1B}[90m" + plain + "\u{1B}[0m")
        #expect(ranges[1].formatted(color: true) == ranges[1].formatted(color: false))
    }

    @Test func weekendsAcrossDST() throws {
        let weekends = [(date(3, 6), date(3, 9), date(3, 10)), (date(10, 30), date(11, 2), date(11, 3))]
        for (friday, monday, tuesday) in weekends {
            let ranges = try tracker().ranges { _, _ in
                [
                    event("Time Off", friday, friday + 86400),
                    event("Sick Leave", monday, tuesday),
                ]
            }
            #expect(ranges.count == 1)
            let range = try #require(ranges.first)
            #expect(range.start == friday)
            #expect(range.end == monday)
            #expect(range.totalDays == 4)
            #expect(range.usedDays == 2)
        }
    }

    @Test func weekendLeaveIsFree() throws {
        let ranges = try tracker().ranges { _, _ in [event("Sick Leave", date(1, 10), date(1, 11))] }
        #expect(ranges.first?.totalDays == 2)
        #expect(ranges.first?.usedDays == 0)
    }

    @Test func chunkBoundariesAndSinceCutoff() throws {
        let tracker = try tracker(since: "2026-01-07")
        var queries: [Range<Date>] = []
        let ranges = tracker.ranges { from, to in
            queries.append(from ..< to)
            return [event("Time Off", date(1, 6), date(1, 9))]
        }
        try #require(queries.count == 2)
        #expect(queries[0].lowerBound == tracker.startDate)
        #expect(queries[0].upperBound == queries[1].lowerBound)
        let duration = queries[0].upperBound.timeIntervalSince(queries[0].lowerBound)
        #expect(duration == 4 * 365 * 86400)
        #expect(ranges.count == 1)
        #expect(ranges.first?.start == tracker.startDate)
        #expect(ranges.first?.usedDays == 2)
    }
}
