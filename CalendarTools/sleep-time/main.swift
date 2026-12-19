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
let earthDay = TimeInterval(24 * 3600)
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

/// Parses an angle such as -1350 or -1181434 (a sign, degrees, minutes, and optional seconds).
func parseAngle(_ string: some StringProtocol, degreeDigits: Int) -> Double? {
    let digits = string.dropFirst()
    guard
        let degrees = Double(digits.prefix(degreeDigits)),
        let minutes = Double(digits.dropFirst(degreeDigits).prefix(2))
    else {
        return nil
    }
    let seconds = Double(digits.dropFirst(degreeDigits + 2)) ?? 0
    return (string.hasPrefix("-") ? -1 : 1) * (degrees + minutes / 60 + seconds / 3600)
}

/// Time zones with the coordinates of their main cities, from the time zone database included in macOS.
let timeZoneLocations: [(timeZone: TimeZone, location: CLLocation)] = {
    guard let table = try? String(contentsOfFile: "/usr/share/zoneinfo/zone.tab", encoding: .utf8) else {
        print("Could not read time zone locations, sleep might be off by a day near the date line")
        return []
    }
    return table.split(separator: "\n").filter { !$0.hasPrefix("#") }.compactMap { line in
        // The columns are a country code, coordinates (e.g., -1350-17144), and a time zone identifier
        let columns = line.split(separator: "\t")
        guard
            columns.count >= 3,
            let timeZone = TimeZone(identifier: String(columns[2])),
            let longitudeStart = columns[1].lastIndex(where: { $0 == "+" || $0 == "-" }),
            let latitude = parseAngle(columns[1][..<longitudeStart], degreeDigits: 2),
            let longitude = parseAngle(columns[1][longitudeStart...], degreeDigits: 3)
        else {
            return nil
        }
        return (timeZone, CLLocation(latitude: latitude, longitude: longitude))
    }
}()

/// The time zone with the main city closest to the location. It can be wrong near time zone borders, but it is
/// sufficient to determine which side of the date line the location is on.
func approximateTimeZone(atLocation location: CLLocationCoordinate2D) -> TimeZone? {
    let location = CLLocation(latitude: location.latitude, longitude: location.longitude)
    return timeZoneLocations.min {
        $0.location.distance(from: location) < $1.location.distance(from: location)
    }?.timeZone
}

/// The civil sunrise at the location on the morning the night of `day` ends. The days are the ones at the location,
/// which can be in another time zone (e.g., for an upcoming trip).
func sunrise(endingNightOf day: Date, atLocation location: CLLocationCoordinate2D) -> Date? {
    // Solar computes the sunrise for the UTC calendar day of the date it is given
    var wakeUpDay = localCalendar.dateComponents([.year, .month, .day], from: addingDays(1, to: day))
    wakeUpDay.hour = 12
    let solarDate = utcCalendar.date(from: wakeUpDay)!
    guard let sunrise = Solar(for: solarDate, coordinate: location)?.civilSunrise else { return nil }

    // Solar assumes that the date line is at 180 degrees, so the sunrise is a day off where the date line bends
    guard let timeZone = approximateTimeZone(atLocation: location) else { return sunrise }
    var locationCalendar = Calendar(identifier: .gregorian)
    locationCalendar.timeZone = timeZone
    wakeUpDay.hour = 6
    let daysLate = (sunrise.timeIntervalSince(locationCalendar.date(from: wakeUpDay)!) / earthDay).rounded()
    if daysLate == 0 { return sunrise }
    return Solar(for: solarDate.addingTimeInterval(-daysLate * earthDay), coordinate: location)?.civilSunrise
}

func sleepInterval(
    forNightOf day: Date,
    atLocation location: CLLocationCoordinate2D,
    withWakeUpOffset wakeUpOffset: TimeInterval
) -> DateInterval? {
    guard let sunrise = sunrise(endingNightOf: day, atLocation: location) else { return nil }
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

/// Whether an existing sleep event starting at `start` needs to be deleted after scheduling the night of `day`.
/// `plannedStart` is the start of the new sleep event, or nil if there is none.
func isReplaced(start: Date, forNightOf day: Date, plannedStart: Date?, at now: Date) -> Bool {
    if let plannedStart = plannedStart {
        // Nights are a day apart, so the event is for the same night if it starts within half a day from the new one
        return abs(start.timeIntervalSince(plannedStart)) < earthDay / 2
    }
    // Nothing replaces the event, so only delete it if it has not started yet
    return start >= max(now, noon(of: day)) && start < noon(of: addingDays(1, to: day))
}

func getBodyCalendar(_ eventStore: EKEventStore) -> EKCalendar? {
    let calendars = eventStore.calendars(for: .event)
    var bodyCalendar: EKCalendar?
    for calendar in calendars where calendar.title == "Body" {
        bodyCalendar = calendar
    }
    return bodyCalendar
}

func getSleepEvents(
    _ eventStore: EKEventStore,
    inCalendar calendar: EKCalendar,
    forNights nights: [Date],
    plannedStarts: [Date]
) -> [EKEvent] {
    // Include all events that can match in isReplaced
    let startDate = ([noon(of: nights.first!)] + plannedStarts.map { $0 - earthDay / 2 }).min()!
    let endDate = ([noon(of: addingDays(1, to: nights.last!))] + plannedStarts.map { $0 + earthDay / 2 }).max()!
    let predicate = eventStore.predicateForEvents(withStart: startDate, end: endDate, calendars: [calendar])
    return eventStore.events(matching: predicate).filter { $0.title == sleepEventName }
}

func deleteSleepEvent(_ eventStore: EKEventStore, _ event: EKEvent) {
    do {
        try eventStore.remove(event, span: .thisEvent)
    } catch {
        print("Could not remove an existing sleep event: ", error.localizedDescription)
    }
}

/// Returns whether the event was saved.
func createSleepEvent(_ eventStore: EKEventStore, inCalendar calendar: EKCalendar, from plan: SleepPlan) -> Bool {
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
        return true
    } catch {
        print("Could not save an event:", error.localizedDescription)
        return false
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
var oldSleepEvents = getSleepEvents(
    eventStore,
    inCalendar: bodyCalendar,
    forNights: nights,
    plannedStarts: plans.compactMap { try? $0.get().interval.start }
)

let dayFormatter = makeFormatter("yyyy-MM-dd")
let timeFormatter = makeFormatter("MM-dd HH:mm")
for (night, plan) in zip(nights, plans) {
    var plannedStart: Date?
    switch plan {
    case let .success(plan):
        let start = timeFormatter.string(from: plan.interval.start)
        let end = timeFormatter.string(from: plan.interval.end)
        print("Night of \(dayFormatter.string(from: night)): \(start) - \(end) at \(plan.location.title ?? "?")")
        // Keep the old events unless the new one is saved
        guard createSleepEvent(eventStore, inCalendar: bodyCalendar, from: plan) else { continue }
        plannedStart = plan.interval.start
    case let .failure(error):
        print("Night of \(dayFormatter.string(from: night)): \(error)")
    }

    let isOld = { (event: EKEvent) in
        isReplaced(start: event.startDate, forNightOf: night, plannedStart: plannedStart, at: Date())
    }
    oldSleepEvents.filter(isOld).forEach { deleteSleepEvent(eventStore, $0) }
    oldSleepEvents.removeAll(where: isOld)
}
