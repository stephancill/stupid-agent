import Foundation
@testable import StupidAgentCore
import Testing

@Suite struct RecentProjectsTests {
    private func session(_ agent: ProjectsAgent, path: String, at seconds: Double) -> ProjectsPastSession {
        ProjectsPastSession(agent: agent, id: "\(path)\(seconds)", title: "t", preview: "", path: path, project: (path as NSString).lastPathComponent, updatedAt: seconds * 1000)
    }

    private func project(_ path: String, at seconds: Double?) -> ProjectsState.Project {
        ProjectsState.Project(path: path, name: (path as NSString).lastPathComponent, lastOpenedAt: seconds.map { $0 * 1000 })
    }

    @Test func mergesComputersNewestFirst() {
        let recents = recentProjects(connections: [
            (id: "a", projects: [project("/a/one", at: 10), project("/a/never", at: nil)], sessions: [session(.opencode, path: "/a/one", at: 5)]),
            (id: "b", projects: [], sessions: [session(.claude, path: "/b/two", at: 20), session(.claude, path: "", at: 30), session(.hermes, path: "/b/h", at: 40)]),
        ])
        #expect(recents.map(\.id) == ["b /b/two", "a /a/one"])
        // Opened later than its session, it keeps the session's agent.
        #expect(recents[1].lastAgent == .opencode)
        #expect(recents[1].date == Date(timeIntervalSince1970: 10))
    }

    @Test func latestSessionPicksTheAgent() {
        let recents = recentProjects(connections: [
            (id: "a", projects: [], sessions: [session(.claude, path: "/p", at: 1), session(.opencode, path: "/p", at: 2)]),
        ])
        #expect(recents.first?.lastAgent == .opencode)
        #expect(recents.first?.agent(among: [.claude, .hermes]) == .claude)
        #expect(recents.first?.agent(among: [.claude, .opencode]) == .opencode)
        #expect(recents.first?.agent(among: [.hermes]) == nil)
    }
}
