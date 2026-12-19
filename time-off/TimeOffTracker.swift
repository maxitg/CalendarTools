import Foundation

// Calendar publishers can supply both the calendar title and the event label.
func singleLine(_ text: String) -> String {
    var result = ""
    for scalar in text.unicodeScalars {
        if scalar.properties.generalCategory == .control || scalar.properties.isBidiControl
            || CharacterSet.newlines.contains(scalar)
        {
            result += "\\u{\(String(scalar.value, radix: 16))}"
        } else {
            result.unicodeScalars.append(scalar)
        }
    }
    return result
}

struct CalendarSelection {
    struct Source {
        let id: String
        let title: String
        let countsLeaveByDefault: Bool
    }

    enum SelectionError: Error, CustomStringConvertible, Equatable {
        case unknown(String)
        case ambiguous(String)

        var description: String {
            switch self {
            case let .unknown(value):
                "Unknown calendar '\(singleLine(value))'. Run time-off --list-calendars to see available calendars."
            case let .ambiguous(value):
                "Multiple calendars named '\(singleLine(value))'. Use an ID from time-off --list-calendars."
            }
        }
    }

    let leaveIDs: Set<String>
    let holidayIDs: Set<String>

    init(sources: [Source], leave: [String], holidays: [String]) throws {
        func resolve(_ selectors: [String]) throws -> Set<String> {
            try Set(selectors.map { value in
                let matches = sources.filter { value.hasPrefix("id:") ? "id:" + $0.id == value : $0.title == value }
                guard let match = matches.first else { throw SelectionError.unknown(value) }
                guard matches.count == 1 else { throw SelectionError.ambiguous(value) }
                return match.id
            })
        }
        leaveIDs = leave.isEmpty ? Set(sources.filter(\.countsLeaveByDefault).map(\.id)) : try resolve(leave)
        holidayIDs = holidays.isEmpty ? Set(sources.map(\.id)) : try resolve(holidays)
    }

    func includes(_ event: TimeOffEvent, from id: String) -> Bool {
        (event.isLeave ? leaveIDs : holidayIDs).contains(id)
    }
}

struct TimeOffEvent {
    let start: Date
    let end: Date
    let name: String?
    let isLeave: Bool

    init?(title: String?, isAllDay: Bool, start: Date?, end: Date?) {
        guard isAllDay, let title, let start, let end, start < end else { return nil }
        let holiday = "Company Holiday: "
        if title.hasPrefix(holiday) {
            isLeave = false
            name = String(title.dropFirst(holiday.count))
        } else if let prefix = ["Time Off", "Sick Leave"].first(where: {
            title == $0 || title.hasPrefix($0 + ": ") || title.hasPrefix($0 + " ")
        }) {
            isLeave = true
            name = title.hasPrefix(prefix + ": ") ? String(title.dropFirst(prefix.count + 2)) : nil
        } else {
            return nil
        }
        self.start = start
        self.end = end
    }
}

struct DayOffRange {
    // Preserve each event's dates before expanding the overall break to include adjacent weekends.
    private struct Entry: Hashable {
        let start: Date
        let end: Date
        let name: String?
        let isLeave: Bool
    }

    let start: Date
    private(set) var end: Date
    private var entries: Set<Entry>
    private var usedDates: Set<Date>
    private let calendar: Calendar

    var totalDays: Int { (calendar.dateComponents([.day], from: start, to: end).day ?? 0) + 1 }
    var usedDays: Int { usedDates.count }

    init?(event: TimeOffEvent, since: Date, until: Date, calendar: Calendar) {
        var first = max(since, calendar.startOfDay(for: event.start))
        let limit = min(until, event.end)
        guard event.start < until, first < limit else { return nil }

        // Count the last day only if the event extends past its midnight.
        var last = calendar.startOfDay(for: limit.addingTimeInterval(-1))
        let name = event.name?.isEmpty == true ? nil : event.name
        entries = [Entry(start: first, end: last, name: name, isLeave: event.isLeave)]
        while first > since, let previous = calendar.adjacentDay(-1, to: first), calendar.isDateInWeekend(previous) {
            first = previous
        }
        while let next = calendar.adjacentDay(1, to: last), next < until, calendar.isDateInWeekend(next) {
            last = next
        }

        var used: Set<Date> = []
        if event.isLeave {
            var date = first
            while date <= last {
                if !calendar.isDateInWeekend(date) { used.insert(date) }
                guard let next = calendar.adjacentDay(1, to: date) else { break }
                date = next
            }
        }

        self.calendar = calendar
        start = first
        end = last
        usedDates = used
    }

    // Ranges arrive in start order. Count each leave date once, even across overlapping queries.
    mutating func mergeIfAdjacent(_ other: DayOffRange) -> Bool {
        guard let next = calendar.adjacentDay(1, to: end), other.start <= next else { return false }
        end = max(end, other.end)
        usedDates.formUnion(other.usedDates)
        entries.formUnion(other.entries)
        return true
    }

    func formatted(color: Bool) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateStyle = .medium
        func dates(_ first: Date, _ last: Date) -> String {
            let from = formatter.string(from: first)
            return first == last ? from : from + " to " + formatter.string(from: last)
        }

        let ordered = entries.sorted {
            if $0.isLeave != $1.isLeave { return $0.isLeave }
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.end != $1.end { return $0.end < $1.end }
            return ($0.name ?? "") < ($1.name ?? "")
        }
        let labels: [String]
        if entries.contains(where: \.isLeave) && entries.contains(where: { !$0.isLeave }) {
            labels = ordered.map { entry in
                let category = entry.isLeave ? "Leave" : "Holiday"
                let label = entry.name.map { " (\(singleLine($0)))" } ?? ""
                return "\(category) \(dates(entry.start, entry.end))\(label)"
            }
        } else {
            var seen = Set<String>()
            labels = ordered.compactMap(\.name).filter { seen.insert($0).inserted }.map(singleLine)
        }
        var result = String(format: "[%2ld/%2ld]  ", usedDays, totalDays) + dates(start, end)
        if !labels.isEmpty { result += ": " + labels.joined(separator: " | ") }
        return color && usedDays == 0 ? "\u{001B}[90m\(result)\u{001B}[0m" : result
    }
}

private extension Calendar {
    func adjacentDay(_ offset: Int, to date: Date) -> Date? {
        self.date(byAdding: .day, value: offset, to: date).map { startOfDay(for: $0) }
    }
}

struct TimeOffTracker {
    enum InputError: Error, CustomStringConvertible {
        case invalidDate
        case invalidTarget

        var description: String {
            switch self {
            case .invalidDate: "Use a valid date in YYYY-MM-DD format for --since."
            case .invalidTarget: "The value of --target-days-per-year is negative or produces too large a budget."
            }
        }
    }

    let startDate: Date
    let budgetDays: Int
    private let calendar: Calendar
    private let now: Date

    init(
        since: String?,
        targetDaysPerYear: Int,
        now: Date = Date(),
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) throws {
        self.calendar = calendar
        self.now = now
        if let since {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = "yyyy-MM-dd"
            guard let date = formatter.date(from: since), formatter.string(from: date) == since else {
                throw InputError.invalidDate
            }
            startDate = calendar.startOfDay(for: date)
        } else {
            startDate = calendar.startOfDay(for: now)
        }
        let years = max(0, now.timeIntervalSince(startDate)) / (365.25 * 24 * 3600)
        guard targetDaysPerYear >= 0, let budget = Int(exactly: floor(years * Double(targetDaysPerYear))) else {
            throw InputError.invalidTarget
        }
        budgetDays = budget
    }

    func ranges(fetch: (Date, Date) -> [TimeOffEvent]) -> [DayOffRange] {
        // EventKit limits a single query to four years. Include upcoming leave and holidays as well.
        let chunk = TimeInterval(4 * 365 * 24 * 3600)
        let until = now + chunk
        var from = startDate
        var ranges: [DayOffRange] = []
        while from < until {
            let to = min(from + chunk, until)
            ranges += fetch(from, to).compactMap {
                DayOffRange(event: $0, since: startDate, until: until, calendar: calendar)
            }
            from = to
        }
        ranges.sort { $0.start < $1.start }

        var result: [DayOffRange] = []
        for range in ranges {
            if !result.isEmpty, result[result.count - 1].mergeIfAdjacent(range) { continue }
            result.append(range)
        }
        return result
    }
}
