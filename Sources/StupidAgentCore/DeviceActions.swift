#if os(iOS)
import EventKit
import Foundation

/// The assistant's tools on the device: Reminders and Calendar through EventKit, alarms and timers through `alarms`,
/// and typing through `insert`. Permissions are granted in the app, which can prompt.
///
/// The keyboard hands alarms to the app (AlarmKit won't authorize it, see `AlarmHandoff`) and types through its text
/// proxy; the app's Action Button request schedules alarms itself and has no field, so `insert` is nil there.
@MainActor
public final class DeviceActions: AssistantActions {
    /// Runs an alarm request and says what happened, for the model.
    public typealias AlarmRunner = @MainActor (AlarmHandoff.Request) async throws -> String

    private let store = EKEventStore()
    private let insert: (@MainActor (String) -> Void)?
    private let alarms: AlarmRunner
    private let calendar: Calendar

    public init(calendar: Calendar = .current, insert: (@MainActor (String) -> Void)?, alarms: @escaping AlarmRunner) {
        self.calendar = calendar
        self.insert = insert
        self.alarms = alarms
    }

    // MARK: Reminders

    public func createReminder(title: String, due: LocalTime?, notes: String?) async throws -> String {
        try requireAccess(to: .reminder)
        guard let list = store.defaultCalendarForNewReminders() else { throw AssistantError("There's no default Reminders list.") }
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.notes = notes
        reminder.calendar = list
        if let due {
            let units: Set<Calendar.Component> = due.hasTime ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day]
            reminder.dueDateComponents = calendar.dateComponents(units, from: due.date)
            // Reminders only notifies for a due time with an alarm on it.
            if due.hasTime { reminder.addAlarm(EKAlarm(absoluteDate: due.date)) }
        }
        try store.save(reminder, commit: true)
        let when = due.map { " due \(LocalTime.format($0.date, hasTime: $0.hasTime, calendar: calendar))" } ?? ""
        return "Added the reminder \"\(title)\"\(when) to \(list.title)."
    }

    public func listReminders() async throws -> String {
        try requireAccess(to: .reminder)
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let calendar = calendar
        // Read into Sendable values on EventKit's queue; reminders themselves can't cross.
        let rows: [(due: Date?, line: String)] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { @Sendable reminders in
                let rows = (reminders ?? []).map { reminder -> (due: Date?, line: String) in
                    let components = reminder.dueDateComponents
                    let due = components.flatMap { calendar.date(from: $0) }
                    let hasTime = components?.hour != nil
                    let suffix = due.map { " (due \(LocalTime.format($0, hasTime: hasTime, calendar: calendar)))" } ?? ""
                    return (due, "- \(reminder.title ?? "Untitled")\(suffix)")
                }
                continuation.resume(returning: rows)
            }
        }
        guard !rows.isEmpty else { return "No incomplete reminders." }
        let sorted = rows.sorted { ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture) }
        return sorted.prefix(50).map(\.line).joined(separator: "\n")
    }

    // MARK: Calendar

    public func createEvent(title: String, start: LocalTime, end: LocalTime?, location: String?, notes: String?) async throws -> String {
        try requireAccess(to: .event)
        guard let target = store.defaultCalendarForNewEvents else { throw AssistantError("There's no default calendar.") }
        let event = EKEvent(eventStore: store)
        event.title = title
        event.location = location
        event.notes = notes
        event.calendar = target
        event.isAllDay = !start.hasTime
        event.startDate = start.date
        if let end, end.date > start.date {
            event.endDate = end.date
        } else {
            event.endDate = start.hasTime ? start.date.addingTimeInterval(3600) : start.date
        }
        try store.save(event, span: .thisEvent, commit: true)
        let range = start.hasTime
            ? "\(LocalTime.format(event.startDate, calendar: calendar)) to \(LocalTime.format(event.endDate, calendar: calendar))"
            : "all day \(LocalTime.format(start.date, hasTime: false, calendar: calendar))"
        return "Added \"\(title)\" \(range) to \(target.title)."
    }

    public func listEvents(from start: Date, to end: Date) async throws -> String {
        try requireAccess(to: .event)
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }
        guard !events.isEmpty else { return "No events in that range." }
        return events.prefix(50).map { event in
            let when = event.isAllDay
                ? "all day \(LocalTime.format(event.startDate, hasTime: false, calendar: calendar))"
                : "\(LocalTime.format(event.startDate, calendar: calendar)) to \(LocalTime.format(event.endDate, calendar: calendar))"
            let place = event.location.map { " at \($0)" } ?? ""
            return "- \(event.title ?? "Untitled"), \(when)\(place)"
        }.joined(separator: "\n")
    }

    private func requireAccess(to type: EKEntityType) throws {
        guard EKEventStore.authorizationStatus(for: type) == .fullAccess else {
            let name = type == .reminder ? "Reminders" : "Calendars"
            throw AssistantError("No access to \(name). Ask the user to allow it in stupid agent → Settings → Permissions.")
        }
    }

    // MARK: Alarms and timers

    public func setAlarm(at date: Date, label: String?) async throws -> String {
        let id = UUID()
        let outcome = try await alarms(.set(id: id, date: date, title: label ?? "Alarm"))
        return "Alarm for \(LocalTime.format(date, calendar: calendar)) (id \(id)): \(outcome)"
    }

    public func setTimer(seconds: Int, label: String?) async throws -> String {
        // A fixed alarm at the end time: AlarmKit's countdown presentation needs a Live Activity widget.
        let date = Date().addingTimeInterval(TimeInterval(seconds))
        let id = UUID()
        let outcome = try await alarms(.set(id: id, date: date, title: label ?? "Timer"))
        let length = Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
        return "\(length) timer, ringing at \(LocalTime.format(date, calendar: calendar)) (id \(id)): \(outcome)"
    }

    public func listAlarms() async throws -> String {
        let alarms = try AlarmHandoff.shared().alarms()
        guard !alarms.isEmpty else { return "No alarms or timers." }
        return alarms.map { "- \($0.title) at \(LocalTime.format($0.date, calendar: calendar)) (id \($0.id.uuidString))" }
            .joined(separator: "\n")
    }

    public func cancelAlarm(id: String) async throws -> String {
        guard let uuid = UUID(uuidString: id) else { throw AssistantError("\(id) isn't an alarm id; get ids from list_alarms.") }
        return try await alarms(.cancel(id: uuid))
    }

    // MARK: Text

    public func insertText(_ text: String) async throws -> String {
        guard let insert else { throw AssistantError("There's no text field to type into.") }
        insert(text)
        return "Typed it."
    }
}

#endif
