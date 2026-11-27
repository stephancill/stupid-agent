import Foundation

/// Alarms are the app's: AlarmKit won't authorize the keyboard (its `requestAuthorization()` fails in the extension
/// with `com.apple.AlarmKit.Alarm` error 1, and the app's grant doesn't carry over). So the keyboard queues requests
/// in the App Group and opens the app with `url`; the app runs them with its own authorization and writes back the
/// alarms it has, which the keyboard lists.
public struct AlarmHandoff {
    /// Opens the app, which then runs the queued requests.
    public static let url = URL(string: "stupidagent://alarms")!

    public enum Request: Codable, Equatable, Sendable {
        case set(id: UUID, date: Date, title: String)
        case cancel(id: UUID)
    }

    /// An alarm the app has scheduled, as it last wrote them.
    public struct Alarm: Codable, Equatable, Sendable {
        public var id: UUID
        public var date: Date
        public var title: String

        public init(id: UUID, date: Date, title: String) {
            self.id = id
            self.date = date
            self.title = title
        }
    }

    private static let requestsKey = "pendingAlarmRequests"
    private static let alarmsKey = "assistantAlarms"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The App Group's handoff, shared by the app and the keyboard.
    public static func shared() throws -> AlarmHandoff {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier) else {
            throw AssistantError("The App Group \(appGroupIdentifier) isn't available; check the entitlements.")
        }
        return AlarmHandoff(defaults: defaults)
    }

    public func enqueue(_ request: Request) throws {
        var requests = try pending()
        requests.append(request)
        defaults.set(try JSONEncoder().encode(requests), forKey: Self.requestsKey)
    }

    public func pending() throws -> [Request] {
        guard let data = defaults.data(forKey: Self.requestsKey) else { return [] }
        return try JSONDecoder().decode([Request].self, from: data)
    }

    /// Drops a request once it has run (or failed), leaving any queued since.
    public func remove(_ request: Request) throws {
        var requests = try pending()
        if let index = requests.firstIndex(of: request) { requests.remove(at: index) }
        defaults.set(try JSONEncoder().encode(requests), forKey: Self.requestsKey)
    }

    /// The alarms that haven't rung yet, soonest first.
    public func alarms(now: Date = Date()) throws -> [Alarm] {
        guard let data = defaults.data(forKey: Self.alarmsKey) else { return [] }
        return try JSONDecoder().decode([Alarm].self, from: data).filter { $0.date > now }.sorted { $0.date < $1.date }
    }

    public func setAlarms(_ alarms: [Alarm]) throws {
        defaults.set(try JSONEncoder().encode(alarms), forKey: Self.alarmsKey)
    }
}
