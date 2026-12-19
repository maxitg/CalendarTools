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

    @Flag(help: "Disable colored output.")
    var noColor = false

    func run() throws {
        let tracker = try TimeOffTracker(since: since, targetDaysPerYear: targetDaysPerYear)
        let store = EKEventStore()
        guard authorizeCalendar(store) else { throw ExitCode.failure }
        let calendars = store.calendars(for: .event).filter {
            !$0.isImmutable && !$0.isSubscribed && $0.allowsContentModifications
        }
        let ranges = tracker.ranges { from, to in
            guard !calendars.isEmpty else { return [] }
            let predicate = store.predicateForEvents(withStart: from, end: to, calendars: calendars)
            return store.events(matching: predicate).compactMap {
                TimeOffEvent(title: $0.title, isAllDay: $0.isAllDay, start: $0.startDate, end: $0.endDate)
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
