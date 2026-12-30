// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import AlarmKit
import Observation
import StupidAgentCore
import SwiftUI

/// Runs the alarm requests the keyboard hands over (see `AlarmHandoff`): AlarmKit only authorizes the app, so the
/// keyboard opens it with `AlarmHandoff.url`. Writes the scheduled alarms back for the keyboard's `list_alarms`.
@MainActor @Observable
final class AlarmScheduler {
    /// One for the app: the scene runs the keyboard's queue and the Action Button's request schedules directly.
    static let shared = AlarmScheduler()

    /// What the last run did, shown in an alert so the user knows to go back.
    var outcome: String?
    private var isRunning = false
    /// AlarmKit fails every call in an iPhone app on a Mac (`com.apple.AlarmKit.Alarm` error 3).
    static let isAvailable = !ProcessInfo.processInfo.isiOSAppOnMac

    func runPending() async {
        guard Self.isAvailable, !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        do {
            let handoff = try AlarmHandoff.shared()
            let requests = try handoff.pending()
            guard #available(iOS 26.0, *) else {
                for request in requests { try handoff.remove(request) }
                if !requests.isEmpty { outcome = "Alarms need iOS 26 or later." }
                return
            }
            var lines: [String] = []
            if !requests.isEmpty {
                let authorized = try await authorize()
                for request in requests {
                    // Each request runs once: a failure is reported, not retried on the next launch.
                    try handoff.remove(request)
                    guard authorized else { continue }
                    do {
                        lines.append(try await run(request, handoff: handoff))
                    } catch {
                        lines.append("Couldn't \(request.verb): \(error.localizedDescription)")
                    }
                }
                if !authorized { lines.append("Alarms aren't allowed. Allow them in Settings → Keyboard.") }
            }
            try handoff.setAlarms(try scheduledAlarms(titles: handoff))
            if !lines.isEmpty { outcome = (lines + ["Go back with the link at the top left."]).joined(separator: "\n") }
        } catch {
            outcome = "Couldn't run the keyboard's alarm request: \(error.localizedDescription)"
        }
    }

    /// Runs one request in the app's process (the Action Button's assistant) and says what happened. It can't prompt
    /// from the background, so alarms must already be allowed.
    func runNow(_ request: AlarmHandoff.Request) async throws -> String {
        guard Self.isAvailable else { throw AssistantError("Alarms and timers can't be set on a Mac. A reminder with a due time can notify the user instead.") }
        guard #available(iOS 26.0, *) else { throw AssistantError("Alarms need iOS 26 or later.") }
        guard AlarmManager.shared.authorizationState == .authorized else {
            throw AssistantError("Alarms aren't allowed. Ask the user to allow them in stupid agent → Settings → Permissions.")
        }
        let handoff = try AlarmHandoff.shared()
        if case let .set(_, date, _) = request, date <= Date() {
            throw AssistantError("That time has already passed.")
        }
        let outcome = try await run(request, handoff: handoff)
        try handoff.setAlarms(try scheduledAlarms(titles: handoff))
        return outcome
    }

    @available(iOS 26.0, *)
    private func authorize() async throws -> Bool {
        switch AlarmManager.shared.authorizationState {
        case .authorized: true
        case .notDetermined: try await AlarmManager.shared.requestAuthorization() == .authorized
        default: false
        }
    }

    @available(iOS 26.0, *)
    private func run(_ request: AlarmHandoff.Request, handoff: AlarmHandoff) async throws -> String {
        switch request {
        case let .set(id, date, title):
            guard date > Date() else { return "\(title) at \(date.formatted(date: .omitted, time: .shortened)) had already passed." }
            let alert = AlarmPresentation.Alert(
                title: LocalizedStringResource("\(title)"),
                stopButton: AlarmButton(text: "Stop", textColor: .white, systemImageName: "stop.circle")
            )
            let attributes = AlarmAttributes(presentation: AlarmPresentation(alert: alert), metadata: AssistantAlarm(), tintColor: .orange)
            _ = try await AlarmManager.shared.schedule(id: id, configuration: .alarm(schedule: .fixed(date), attributes: attributes))
            // Keep the title for list_alarms: AlarmKit doesn't return it.
            try handoff.setAlarms(try handoff.alarms() + [AlarmHandoff.Alarm(id: id, date: date, title: title)])
            return "\(title) set for \(date.formatted(date: .omitted, time: .shortened))."
        case let .cancel(id):
            try AlarmManager.shared.cancel(id: id)
            return "Cancelled the alarm."
        }
    }

    /// AlarmKit's alarms with the titles the handoff kept; one set elsewhere is called "Alarm".
    private func scheduledAlarms(titles handoff: AlarmHandoff) throws -> [AlarmHandoff.Alarm] {
        guard #available(iOS 26.0, *) else { return [] }
        let known = Dictionary(try handoff.alarms(now: .distantPast).map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        return try AlarmManager.shared.alarms.compactMap { alarm in
            guard case let .fixed(date)? = alarm.schedule else { return nil }
            return AlarmHandoff.Alarm(id: alarm.id, date: date, title: known[alarm.id] ?? "Alarm")
        }
    }
}

/// AlarmKit's metadata for the assistant's alarms; it carries nothing.
@available(iOS 26.0, *)
struct AssistantAlarm: AlarmMetadata {}

private extension AlarmHandoff.Request {
    var verb: String {
        switch self {
        case let .set(_, _, title): "set \(title)"
        case .cancel: "cancel the alarm"
        }
    }
}

#endif
