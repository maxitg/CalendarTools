import ArgumentParser
import EventKit

struct TimeOff: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Track your time off.",
        subcommands: [List.self],
        defaultSubcommand: List.self
    )
}

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List time off, including upcoming events, and the budget accrued through today."
    )

    @Option(help: "Start date in YYYY-MM-DD format (default: today).")
    var since: String?

    @Option(help: "Target number of days off per year.")
    var targetDaysPerYear: Int = 18

    @Flag(help: "List readable calendars and their IDs, marking default leave sources, then exit.")
    var listCalendars = false

    @Option(help: """
    Count leave only from this calendar (exact name or id:<identifier> from --list-calendars). Repeat as needed.
    Defaults to writable, non-subscribed calendars, including shared calendars. Use IDs to select trusted calendars.
    """)
    var leaveCalendar: [String] = []

    @Option(help: """
    Include holidays only from this calendar (exact name or id:<identifier> from --list-calendars). Repeat as needed.
    By default, include holidays from all readable calendars.
    """)
    var holidayCalendar: [String] = []

    @Flag(help: "Disable colored output.")
    var noColor = false

    func run() throws {
        let tracker = try TimeOffTracker(since: since, targetDaysPerYear: targetDaysPerYear)
        let store = EKEventStore()
        guard authorizeCalendar(store) else { throw ExitCode.failure }

        let calendars = store.calendars(for: .event)
        let sources = calendars.map {
            CalendarSelection.Source(
                id: $0.calendarIdentifier,
                title: $0.title,
                countsLeaveByDefault: $0.allowsContentModifications && !$0.isSubscribed
            )
        }
        if listCalendars {
            for (calendar, source) in zip(calendars, sources) {
                let account = calendar.source?.title ?? ""
                let marker = source.countsLeaveByDefault ? "[default leave]" : "[holidays only by default]"
                print(singleLine("id:\(source.id)  \(marker)  \(source.title) (\(account))"))
            }
            return
        }

        let selection = try CalendarSelection(sources: sources, leave: leaveCalendar, holidays: holidayCalendar)
        let ids = selection.leaveIDs.union(selection.holidayIDs)
        let selected = calendars.filter { ids.contains($0.calendarIdentifier) }
        let ranges = tracker.ranges { from, to in
            guard !selected.isEmpty else { return [] }
            let predicate = store.predicateForEvents(withStart: from, end: to, calendars: selected)
            return store.events(matching: predicate).compactMap { event in
                guard
                    let id = event.calendar?.calendarIdentifier,
                    let parsed = TimeOffEvent(
                        title: event.title, isAllDay: event.isAllDay, start: event.startDate, end: event.endDate
                    ),
                    selection.includes(parsed, from: id)
                else { return nil }
                return parsed
            }
        }

        let environment = ProcessInfo.processInfo.environment
        let color = !noColor && isatty(STDOUT_FILENO) != 0 && environment["TERM"] != "dumb"
            && (environment["NO_COLOR"] ?? "").isEmpty
        for range in ranges {
            print(range.formatted(color: color))
        }
        if ranges.isEmpty {
            print("No time off found")
        }

        let totalUsed = ranges.reduce(0) { $0 + $1.usedDays }
        print()
        print("Total used: \(totalUsed)")
        print("Budget: \(tracker.budgetDays)")
    }
}
