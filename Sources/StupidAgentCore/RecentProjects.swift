import Foundation

/// A project on a connection that was worked in lately, for starting a chat in it again.
public struct RecentProject: Identifiable, Hashable, Sendable {
    public let connectionId: String
    public let path: String
    public let name: String
    public let date: Date
    /// The agent of its latest session, when one is known.
    public let lastAgent: ProjectsAgent?

    public var id: String { "\(connectionId) \(path)" }

    /// The agent a tap starts: the last one used there when the connection still has it, else its first coding agent.
    public func agent(among available: [ProjectsAgent]) -> ProjectsAgent? {
        let coding = available.filter { $0 != .hermes }
        if let lastAgent, coding.contains(lastAgent) { return lastAgent }
        return coding.first
    }
}

/// The projects worked in most recently across connections, newest first: each connection's projects by when they were
/// last opened, and the projects of its sessions by when they were last updated.
public func recentProjects(
    connections: [(id: String, projects: [ProjectsState.Project], sessions: [ProjectsPastSession])],
    limit: Int = 5
) -> [RecentProject] {
    var byId: [String: RecentProject] = [:]
    func add(_ project: RecentProject) {
        guard let existing = byId[project.id] else {
            byId[project.id] = project
            return
        }
        let newer = project.date > existing.date ? project : existing
        byId[project.id] = RecentProject(
            connectionId: newer.connectionId, path: newer.path, name: newer.name, date: newer.date,
            lastAgent: (project.lastAgent != nil && (existing.lastAgent == nil || project.date > existing.date)) ? project.lastAgent : existing.lastAgent
        )
    }
    for connection in connections {
        for project in connection.projects {
            guard let date = project.lastOpened else { continue }
            add(RecentProject(connectionId: connection.id, path: project.path, name: project.name, date: date, lastAgent: nil))
        }
        for session in connection.sessions where !session.path.isEmpty && session.agent != .hermes {
            add(RecentProject(connectionId: connection.id, path: session.path, name: session.project, date: session.updated, lastAgent: session.agent))
        }
    }
    return Array(byId.values.sorted { $0.date != $1.date ? $0.date > $1.date : $0.id < $1.id }.prefix(limit))
}
