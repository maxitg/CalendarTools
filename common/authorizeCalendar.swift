import EventKit

func authorizeCalendar(_ eventStore: EKEventStore) -> Bool {
    let denied = "Calendar access denied. Allow full access in System Settings under Privacy & Security > Calendars."
    func report(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    switch EKEventStore.authorizationStatus(for: .event) {
    case .notDetermined:
        let semaphore = DispatchSemaphore(value: 0)
        eventStore.requestFullAccessToEvents { granted, error in
            if let error {
                report("Error requesting Calendar access: \(error.localizedDescription)")
            } else if !granted {
                report(denied)
            }
            semaphore.signal()
        }
        semaphore.wait()
        return EKEventStore.authorizationStatus(for: .event) == .fullAccess
    case .fullAccess:
        return true
    case .writeOnly:
        report("Write-only access is insufficient. Allow full access to read calendar events.")
    case .denied:
        report(denied)
    case .restricted:
        report("Access to Calendar is restricted")
    @unknown default:
        report("Unknown error accessing Calendar")
    }
    return false
}
