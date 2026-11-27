#if os(iOS)
import EventKit
import StupidAgentCore
import SwiftUI

/// The keyboard assistant's tools on the device: Reminders and Calendar through EventKit, alarms and timers handed to
/// the app (`AlarmHandoff`), and typing through the keyboard's text proxy. Permissions are granted in the app, which can prompt.
@MainActor
final class DeviceActions: AssistantActions {
    private let store = EKEventStore()
    private let insert: @MainActor (String) -> Void
    private let openApp: @MainActor (URL) async -> Bool
    private let calendar: Calendar

    init(calendar: Calendar = .current, insert: @escaping @MainActor (String) -> Void, openApp: @escaping @MainActor (URL) async -> Bool) {
        self.calendar = calendar
        self.insert = insert
        self.openApp = openApp
    }

    // MARK: Reminders

    func createReminder(title: String, due: LocalTime?, notes: String?) async throws -> String {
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

    func listReminders() async throws -> String {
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

    func createEvent(title: String, start: LocalTime, end: LocalTime?, location: String?, notes: String?) async throws -> String {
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

    func listEvents(from start: Date, to end: Date) async throws -> String {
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
            throw AssistantError("No access to \(name). Ask the user to allow it in stupid agent → Settings → Keyboard.")
        }
    }

    // MARK: Alarms and timers

    // AlarmKit won't authorize the keyboard, so the app schedules: see `AlarmHandoff`.

    func setAlarm(at date: Date, label: String?) async throws -> String {
        let id = try await handOff(.set(id: UUID(), date: date, title: label ?? "Alarm"))
        return "Opened stupid agent to set an alarm for \(LocalTime.format(date, calendar: calendar)) (id \(id)). The user returns with the back link at the top left."
    }

    func setTimer(seconds: Int, label: String?) async throws -> String {
        // A fixed alarm at the end time: AlarmKit's countdown presentation needs a Live Activity widget.
        let date = Date().addingTimeInterval(TimeInterval(seconds))
        let id = try await handOff(.set(id: UUID(), date: date, title: label ?? "Timer"))
        return "Opened stupid agent to start a \(Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))) timer, ringing at \(LocalTime.format(date, calendar: calendar)) (id \(id)). The user returns with the back link at the top left."
    }

    func listAlarms() async throws -> String {
        let alarms = try AlarmHandoff.shared().alarms()
        guard !alarms.isEmpty else { return "No alarms or timers." }
        return alarms.map { "- \($0.title) at \(LocalTime.format($0.date, calendar: calendar)) (id \($0.id.uuidString))" }
            .joined(separator: "\n")
    }

    func cancelAlarm(id: String) async throws -> String {
        guard let uuid = UUID(uuidString: id) else { throw AssistantError("\(id) isn't an alarm id; get ids from list_alarms.") }
        _ = try await handOff(.cancel(id: uuid))
        return "Opened stupid agent to cancel it."
    }

    /// Queues the request for the app and opens it; a request the app can't be opened for is taken back.
    private func handOff(_ request: AlarmHandoff.Request) async throws -> UUID {
        let handoff = try AlarmHandoff.shared()
        try handoff.enqueue(request)
        guard await openApp(AlarmHandoff.url) else {
            try handoff.remove(request)
            throw AssistantError("The keyboard couldn't open stupid agent to schedule it.")
        }
        return switch request {
        case let .set(id, _, _), let .cancel(id): id
        }
    }

    // MARK: Text

    func insertText(_ text: String) async throws -> String {
        insert(text)
        return "Typed it."
    }
}

#endif
