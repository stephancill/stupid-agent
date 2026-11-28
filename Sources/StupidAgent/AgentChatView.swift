// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import StupidChatKit
import SwiftUI

/// A conversation with the agent: stupid chatkit's chat screen, with Stop while the agent works and the alert that
/// asks before a file changes or a script runs.
struct AgentChatView: View {
    @Bindable var session: AgentSession
    @Environment(AppModel.self) private var app
    @State private var choosingModel = false

    var body: some View {
        // The adapter is made once for the chat; the state it sets lives as long as this view does.
        NetworkChatView(viewModel: AdapterChatViewModel(adapter: AgentChatAdapter(session: session, app: app, chooseModel: { choosingModel = true }), accountId: "local"))
            .id(session.conversation.id)
            .sheet(isPresented: $choosingModel) {
                ModelPickerView()
            }
            .alert(
                session.pendingApproval?.title ?? "",
                isPresented: Binding(get: { session.pendingApproval != nil }, set: { if !$0 { session.resolveApproval(.deny) } })
            ) {
                Button("Don't Allow", role: .cancel) { session.resolveApproval(.deny) }
                Button("Allow") { session.resolveApproval(.allow) }
                if session.pendingApproval?.offersAllowForChat == true {
                    Button("Allow for This Chat") { session.resolveApproval(.allowForChat) }
                }
            } message: {
                Text(session.pendingApproval?.message ?? "")
            }
            .alert("Couldn't Send", isPresented: Binding(get: { session.notice != nil }, set: { if !$0 { session.notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(session.notice ?? "")
            }
    }
}
#endif
