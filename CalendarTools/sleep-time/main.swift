import CoreLocation
import EventKit
import Foundation
import Solar

func authorizeCalendar(_ eventStore: EKEventStore) -> Bool {
    let semaphore = DispatchSemaphore(value: 0)
    var authorizationGranted = false
    let accessDeniedMessage = "User denied Calendar access"

    switch EKEventStore.authorizationStatus(for: .event) {
    case .notDetermined:
        eventStore.requestFullAccessToEvents { granted, error in
            if let error = error {
                print("Error requesting Calendar access: \(error.localizedDescription)")
            } else if !granted {
                print(accessDeniedMessage)
            }
            authorizationGranted = granted
            semaphore.signal()
        }
        semaphore.wait() // Wait until the user responds
    case .fullAccess:
        authorizationGranted = true
    case .writeOnly:
        print("Write-only access is insufficient, read access is required")
    case .denied:
        print(accessDeniedMessage)
    case .restricted:
        print("Access to Calendar is restricted")
    @unknown default:
        print("Unknown error occured while accessing Calendar")
    }

    return authorizationGranted
}

let dunov = TimeInterval(308)
let trenov = 16 * dunov
let sleepEventName = "Sleep"

// Nights are identified by the local calendar day they start on: the night of `day` ends with the sunrise on the
// following day.

let localCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    return calendar
}()

let utcCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

func addingDays(_ count: Int, to day: Date) -> Date {
    localCalendar.date(byAdding: .day, value: count, to: day)!
}

func noon(of day: Date) -> Date {
    localCalendar.date(bySettingHour: 12, minute: 0, second: 0, of: day)!
}

/// Parses a hex number with an optional sign and an optional "0x" prefix.
func parseHex(_ string: some StringProtocol) -> Int? {
    var digits = Substring(string)
    var sign = ""
    if let first = digits.first, first == "-" || first == "+" {
        sign = String(first)
        digits = digits.dropFirst()
    }
    if digits.lowercased().hasPrefix("0x") {
        digits = digits.dropFirst(2)
    }
    guard let first = digits.first, first.isHexDigit else { return nil }
    return Int(sign + digits, radix: 16)
}

struct LocationData {
    var location: EKStructuredLocation
    // 2 dunovs -- brush teeth
    // 2 dunovs -- get a drink
    // 4 dunovs -- get to the trailhead
    var wakeUpOffset = TimeInterval(-8 * dunov)
}

func getUserLocation(_ eventStore: EKEventStore, forNightOf day: Date) -> LocationData? {
    let calendars = eventStore.calendars(for: .event)
    var userCalendars: [EKCalendar] = []
    for calendar in calendars {
        if !calendar.isImmutable, !calendar.isSubscribed, calendar.allowsContentModifications {
            userCalendars.append(calendar)
        }
    }
    // Only all-day events covering both the day the night starts on and the following day apply to the night.
    let dayNoon = noon(of: day)
    let nextDayNoon = noon(of: addingDays(1, to: day))
    let predicate = eventStore.predicateForEvents(withStart: dayNoon, end: nextDayNoon, calendars: userCalendars)
    let events = eventStore.events(matching: predicate)
    var shortestDuration = TimeInterval.greatestFiniteMagnitude
    var shortestEvent: EKEvent?
    var wakeUpOffset: TimeInterval?
    for event in events {
        if !event.isAllDay {
            continue
        }
        if event.startDate > dayNoon || event.endDate < nextDayNoon { continue }
        if event.title == "Stay: nil" {
            return nil
        }
        let wakeUpOffsetDunovPrefix = "WakeUpOffsetDunov: "
        if event.title.hasPrefix(wakeUpOffsetDunovPrefix) {
            if let value = parseHex(event.title.dropFirst(wakeUpOffsetDunovPrefix.count)) {
                wakeUpOffset = Double(value) * dunov
            } else {
                print("Could not parse a hex number of dunovs in \"\(event.title ?? "")\"")
            }
        }
        guard event.structuredLocation?.geoLocation?.coordinate != nil else { continue }
        let duration = event.endDate.timeIntervalSince(event.startDate)
        if duration < shortestDuration {
            shortestDuration = duration
            shortestEvent = event
        }
    }
    guard shortestEvent != nil else { return nil }
    var locationData = LocationData(location: shortestEvent!.structuredLocation!)
    if wakeUpOffset != nil {
        locationData.wakeUpOffset = wakeUpOffset!
    }
    return locationData
}

/// Solar computes the sunrise for the UTC calendar day of the date it is given, so this returns noon UTC of the local
/// calendar day the night ends on.
func solarDate(forNightOf day: Date) -> Date {
    let wakeUpDay = localCalendar.dateComponents([.year, .month, .day], from: addingDays(1, to: day))
    return utcCalendar.date(
        from: DateComponents(year: wakeUpDay.year, month: wakeUpDay.month, day: wakeUpDay.day, hour: 12)
    )!
}

func sleepInterval(
    forNightOf day: Date,
    atLocation location: CLLocationCoordinate2D,
    withWakeUpOffset wakeUpOffset: TimeInterval
) -> DateInterval? {
    guard let sunrise = Solar(for: solarDate(forNightOf: day), coordinate: location)?.civilSunrise else {
        return nil
    }
    // 68 dunovs -- sleep (should be between 50 and 70)
    let sleepDuration = 0x68 * dunov
    return DateInterval(start: sunrise.addingTimeInterval(-sleepDuration + wakeUpOffset), duration: sleepDuration)
}

struct SleepPlan {
    var interval: DateInterval
    var location: EKStructuredLocation
}

enum PlanError: Error, CustomStringConvertible {
    case noLocation
    case noSleepInterval

    var description: String {
        switch self {
        case .noLocation: "Could not find a location"
        case .noSleepInterval: "Could not find a sleep interval"
        }
    }
}

func planSleep(_ eventStore: EKEventStore, forNightOf day: Date) -> Result<SleepPlan, PlanError> {
    guard let locationData = getUserLocation(eventStore, forNightOf: day) else {
        return .failure(.noLocation)
    }
    guard
        let interval = sleepInterval(
            forNightOf: day,
            atLocation: locationData.location.geoLocation!.coordinate,
            withWakeUpOffset: locationData.wakeUpOffset
        )
    else {
        return .failure(.noSleepInterval)
    }
    return .success(SleepPlan(interval: interval, location: locationData.location))
}

/// The nights to schedule when running at `now`: `count` nights starting with tonight (even if its sleep has already
/// started), preceded by last night if its sleep has not ended yet.
func nightsToSchedule(count: Int, at now: Date, sleepEnd: (Date) -> Date?) -> [Date] {
    let tonight = localCalendar.startOfDay(for: now)
    let lastNight = addingDays(-1, to: tonight)
    let isLastNightOngoing = sleepEnd(lastNight).map { $0 > now } ?? false
    return (isLastNightOngoing ? [lastNight] : []) + (0 ..< count).map { addingDays($0, to: tonight) }
}

/// Whether an existing sleep event from `start` to `end` needs to be deleted before creating the `planned` events for
/// `nights`. That is the case if it starts during these nights (from noon of the first day to noon after the last one),
/// or if it overlaps one of the planned events (which can start before noon at locations in other time zones).
func isReplaced(start: Date, end: Date, nights: [Date], planned: [DateInterval]) -> Bool {
    let windowStart = noon(of: nights.first!)
    let windowEnd = noon(of: addingDays(1, to: nights.last!))
    return (windowStart <= start && start < windowEnd) || planned.contains { start < $0.end && $0.start < end }
}

func getBodyCalendar(_ eventStore: EKEventStore) -> EKCalendar? {
    let calendars = eventStore.calendars(for: .event)
    var bodyCalendar: EKCalendar?
    for calendar in calendars where calendar.title == "Body" {
        bodyCalendar = calendar
    }
    return bodyCalendar
}

func deleteOldSleepEvents(
    _ eventStore: EKEventStore,
    inCalendar calendar: EKCalendar,
    forNights nights: [Date],
    replacedBy planned: [DateInterval]
) {
    let searchStart = ([noon(of: nights.first!)] + planned.map(\.start)).min()!
    let searchEnd = ([noon(of: addingDays(1, to: nights.last!))] + planned.map(\.end)).max()!
    let predicate = eventStore.predicateForEvents(withStart: searchStart, end: searchEnd, calendars: [calendar])
    let allEvents = eventStore.events(matching: predicate)
    for event in allEvents
        where event.title == sleepEventName
        && isReplaced(start: event.startDate, end: event.endDate, nights: nights, planned: planned)
    {
        do {
            try eventStore.remove(event, span: .thisEvent)
        } catch {
            print("Could not remove an existing sleep event: ", error.localizedDescription)
        }
    }
}

func createSleepEvent(_ eventStore: EKEventStore, inCalendar calendar: EKCalendar, from plan: SleepPlan) {
    let sleepEvent = EKEvent(eventStore: eventStore)

    //  We need to deep copy the location to avoid corrupting the original event
    let newLocation = EKStructuredLocation()
    newLocation.title = plan.location.title
    newLocation.geoLocation = plan.location.geoLocation
    sleepEvent.structuredLocation = newLocation

    sleepEvent.isAllDay = false
    sleepEvent.startDate = plan.interval.start
    sleepEvent.endDate = plan.interval.end
    sleepEvent.availability = .busy
    sleepEvent.calendar = calendar
    sleepEvent.title = sleepEventName
    sleepEvent.alarms = [EKAlarm(relativeOffset: TimeInterval(-4 * dunov))]
    do {
        try eventStore.save(sleepEvent, span: .thisEvent, commit: true)
    } catch {
        print("Could not save an event:", error.localizedDescription)
    }
}

func makeFormatter(_ format: String) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = localCalendar
    formatter.timeZone = localCalendar.timeZone
    formatter.dateFormat = format
    return formatter
}

// MARK: - Main

var nightCount = 1
if CommandLine.arguments.count > 1 {
    guard let count = parseHex(CommandLine.arguments[1]), count > 0 else {
        print("Usage: sleep-time [number of nights to schedule in hex, 1 by default]")
        exit(1)
    }
    nightCount = count
}

let eventStore = EKEventStore()
if !authorizeCalendar(eventStore) {
    print("Could not get calendar access, cannot determine location or write events")
    exit(1)
}

guard let bodyCalendar = getBodyCalendar(eventStore) else {
    print("Could not find Body calendar")
    exit(1)
}

let nights = nightsToSchedule(count: nightCount, at: Date()) { night in
    (try? planSleep(eventStore, forNightOf: night).get())?.interval.end
}
let plans = nights.map { planSleep(eventStore, forNightOf: $0) }

deleteOldSleepEvents(
    eventStore,
    inCalendar: bodyCalendar,
    forNights: nights,
    replacedBy: plans.compactMap { try? $0.get().interval }
)

let dayFormatter = makeFormatter("yyyy-MM-dd")
let timeFormatter = makeFormatter("MM-dd HH:mm")
for (night, plan) in zip(nights, plans) {
    switch plan {
    case let .success(plan):
        let start = timeFormatter.string(from: plan.interval.start)
        let end = timeFormatter.string(from: plan.interval.end)
        print("Night of \(dayFormatter.string(from: night)): \(start) - \(end) at \(plan.location.title ?? "?")")
        createSleepEvent(eventStore, inCalendar: bodyCalendar, from: plan)
    case let .failure(error):
        print("Night of \(dayFormatter.string(from: night)): \(error)")
    }
}
