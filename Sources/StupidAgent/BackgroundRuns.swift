// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import BackgroundTasks
import OSLog
import StupidAgentCore
import SwiftUI
import UIKit

private let log = Logger(subsystem: "net.stupidtech.StupidAgent", category: "background")

/// Keeps the agent's runs going when the user switches apps, and retries one that iOS cut off anyway.
///
/// - While any run is going, a UIKit background task asks for the usual half minute after the app leaves.
/// - On iOS 26, as the app leaves (the scene turns inactive) with a run going, a continued processing task asks for
///   as long as the run takes. iOS shows its progress in a Live Activity, where the user can also stop it. It ends
///   when the runs do, or when the app comes back.
/// - A run going when the app left whose response then failed (iOS suspended the app and the connection dropped) is
///   retried once, when the app is in front again.
@MainActor
final class BackgroundRuns {
    /// Continued processing tasks are registered and submitted as `<prefix>.<uuid>`; Info.plist permits `<prefix>.*`.
    static let taskPrefix = "net.stupidtech.StupidAgent.run"

    private struct Run {
        weak var session: AgentSession?
        /// The app left while this run was going.
        var interrupted: Bool
    }

    private var runs: [UUID: Run] = [:]
    /// Sessions whose interrupted run failed while the app was away, retried when it's active.
    private var retries: [UUID: AgentSession] = [:]
    private var isActive = true
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// The continued processing task while iOS runs it (`BGContinuedProcessingTask`, iOS 26).
    private var continued: BGTask?
    private var lastProgress = Date.distantPast
    /// Moves the continued task's progress while a script, command or request runs without any events.
    private var heartbeat: Task<Void, Never>?
    /// Told when no run is going any more.
    var onAllEnded: (@MainActor () -> Void)?

    /// Follows a session's runs.
    func observe(_ session: AgentSession, id: UUID) {
        session.onActivity = { [weak self, weak session] activity in
            guard let self, let session else { return }
            switch activity {
            case .started: started(session, id: id)
            case .progressed: progressed()
            case let .ended(failed): ended(session, id: id, failed: failed)
            }
        }
    }

    func sceneChanged(to phase: ScenePhase) {
        switch phase {
        case .active:
            isActive = true
            // In front again: the Live Activity has nothing left to show.
            finishContinued(success: true)
            // The half minute may have been used up while away: ask again, for the next time the user leaves.
            if !runs.isEmpty { beginBackgroundTask() }
            let pending = retries
            retries = [:]
            for (id, session) in pending {
                log.info("retrying \(id, privacy: .public), cut off in the background")
                session.retry()
            }
        case .inactive, .background:
            guard isActive else { return }
            isActive = false
            for id in runs.keys { runs[id]?.interrupted = true }
            // Submitted while still in front: iOS takes continued processing only from the foreground app.
            if !runs.isEmpty, #available(iOS 26.0, *) { submitContinued() }
        @unknown default:
            break
        }
    }

    private func started(_ session: AgentSession, id: UUID) {
        runs[id] = Run(session: session, interrupted: !isActive)
        retries[id] = nil
        beginBackgroundTask()
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "agent-run") { [weak self] in
            MainActor.assumeIsolated {
                log.info("background time ran out")
                self?.endBackgroundTask()
            }
        }
    }

    private func ended(_ session: AgentSession, id: UUID, failed: Bool) {
        let run = runs.removeValue(forKey: id)
        if failed, run?.interrupted == true {
            if isActive {
                log.info("retrying \(id, privacy: .public), cut off in the background")
                session.retry()
            } else {
                retries[id] = session
            }
        }
        guard runs.isEmpty else { return }
        endBackgroundTask()
        finishContinued(success: !failed)
        onAllEnded?()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: Continued processing (iOS 26)

    /// Streamed text, finished tools and the heartbeat move the Live Activity's progress, at most twice a second. A
    /// run's length isn't known, so it creeps toward the end without reaching it.
    private func progressed() {
        guard #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask else { return }
        guard Date().timeIntervalSince(lastProgress) >= 0.5 else { return }
        let progress = task.progress
        let remaining = progress.totalUnitCount - progress.completedUnitCount
        guard remaining > 1 else { return }
        lastProgress = Date()
        progress.completedUnitCount += max(1, remaining / 200)
    }

    /// A tool call sends no events until it ends, and iOS ends tasks with little progress first. Not while every run
    /// waits for the user's approval: nothing is being done then.
    private func startHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                if runs.values.contains(where: { $0.session.map { $0.work != .waiting } ?? false }) { progressed() }
            }
        }
    }

    /// Registers a handler for this request's own identifier, then submits it. Info.plist permits `<prefix>.*`, but
    /// the handler must be registered under the exact identifier submitted: one registered as `<prefix>.*` doesn't
    /// match, and iOS answers such a submission with an assertion that aborts the app (builds 11 and 12 crashed on leaving
    /// the app mid-reply). Continued processing tasks may register after launch, and each identifier is new, so it's
    /// registered once.
    @available(iOS 26.0, *)
    private func submitContinued() {
        guard continued == nil else { return }
        let identifier = "\(Self.taskPrefix).\(UUID().uuidString)"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            nonisolated(unsafe) let task = task
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask else { return }
                guard let self else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.began(task)
            }
        }
        guard registered else {
            log.error("continued processing isn't permitted for \(identifier, privacy: .public): check BGTaskSchedulerPermittedIdentifiers")
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Agent is working", subtitle: subtitle)
        // Now or not at all: a run queued for later would be cut off anyway.
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            log.error("continued processing refused: \(error.localizedDescription, privacy: .public)")
        }
    }

    @available(iOS 26.0, *)
    private func began(_ task: BGContinuedProcessingTask) {
        // Back in front, or done, before iOS started it.
        guard !isActive, !runs.isEmpty else {
            task.setTaskCompleted(success: true)
            return
        }
        continued = task
        task.progress.totalUnitCount = 1_000_000
        task.progress.completedUnitCount = 1
        task.updateTitle("Agent is working", subtitle: subtitle)
        startHeartbeat()
        task.expirationHandler = { [weak self] in
            // The user stopped it, or iOS needed the resources. The run is cut off when the app is suspended, and
            // retried when the app is back.
            Task { @MainActor in
                log.info("continued processing expired")
                self?.finishContinued(success: false)
            }
        }
    }

    private func finishContinued(success: Bool) {
        guard let task = continued else { return }
        continued = nil
        heartbeat?.cancel()
        heartbeat = nil
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = task.progress.totalUnitCount
        }
        task.setTaskCompleted(success: success)
    }

    /// The conversation the Live Activity names: the one run, or how many.
    private var subtitle: String {
        let sessions = runs.values.compactMap(\.session)
        return sessions.count == 1 ? sessions[0].conversation.title : "\(sessions.count) chats"
    }
}
#endif
