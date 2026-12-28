// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI
import UIKit

/// Asks the user about an action in manual review: all of what it would do, then Allow or Don't Allow.
private struct ActionApprovalView: View {
    let approval: ActionApproval
    let answer: (Bool) -> Void

    var body: some View {
        NavigationStack {
            List {
                if let subagent = approval.subagent {
                    Section("Asked by an Agent It Started") { Text(subagent) }
                        .textCase(nil)
                }
                if approval.purpose != nil || approval.readUntrusted {
                    Section {
                        if let purpose = approval.purpose {
                            Text(purpose)
                        }
                        if approval.readUntrusted {
                            Label("This chat has read web pages or text from another chat or computer, which can contain instructions that aren't yours.", systemImage: "exclamationmark.triangle")
                        }
                    } header: {
                        if approval.purpose != nil { Text("The Agent Says") }
                    }
                }
                ForEach(Array(approval.parts.enumerated()), id: \.offset) { _, part in
                    Section(part.label) {
                        Text(part.text.isEmpty ? "Empty" : part.text)
                            .foregroundStyle(part.text.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                    }
                    .textCase(nil)
                }
            }
            .navigationTitle(approval.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Don't Allow") { answer(false) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Allow") { answer(true) }
                }
            }
        }
    }
}

/// Shows a chat's pending approval over whatever is on screen. The browser and views are presented with UIKit over
/// the chat, where a SwiftUI sheet of the chat's couldn't show.
@MainActor
final class ActionApprovalPresenter {
    private var controller: UIViewController?
    private var presenting: Task<Void, Never>?

    /// Matches the screen to the session: its pending approval's sheet, or none.
    func update(for session: AgentSession) {
        hide()
        guard let approval = session.pendingApproval else { return }
        presenting = Task {
            while !Task.isCancelled {
                // UIKit drops a presentation made while another sheet, such as the last approval's, is still moving.
                if let top = ViewHost.topController(), top.presentedViewController == nil, !top.isBeingPresented, !top.isBeingDismissed,
                   top.transitionCoordinator == nil {
                    present(approval, for: session, from: top)
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func hide() {
        presenting?.cancel()
        presenting = nil
        controller?.presentingViewController?.dismiss(animated: true)
        controller = nil
    }

    private func present(_ approval: ActionApproval, for session: AgentSession, from top: UIViewController) {
        let hosting = UIHostingController(rootView: ActionApprovalView(approval: approval) { [weak session] allowed in
            session?.answerApproval(approval.id, allowed: allowed)
        })
        // Swiping it away would leave the run waiting without an answer.
        hosting.isModalInPresentation = true
        hosting.sheetPresentationController?.detents = [.medium(), .large()]
        hosting.sheetPresentationController?.prefersGrabberVisible = true
        controller = hosting
        top.present(hosting, animated: true)
    }
}
#endif
