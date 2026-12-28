// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import PiAI
import StupidAgentCore
import StupidChatKit
import SwiftUI

/// A conversation with the agent: stupid chatkit's chat screen, with Stop while the agent works and the model
/// menu.
struct AgentChatView: View {
    /// The chatkit account of the chats on this device.
    static let accountId = "local"

    @Bindable var session: AgentSession
    /// A subagent's chat, which can only be read.
    var isSubagent = false
    /// Opens the chat of an agent this one started.
    var openSubagent: (UUID) -> Void = { _ in }
    /// Opens a chat forked from this one.
    var openFork: (UUID) -> Void = { _ in }
    @Environment(AppModel.self) private var app
    @State private var choosingModel = false
    @State private var showsSubagents = false
    @State private var showsInfo = false
    @State private var approvals = ActionApprovalPresenter()

    var body: some View {
        AgentChatScreen(session: session, app: app, isReadOnly: isSubagent, showsInfo: $showsInfo, openFork: openFork)
            .id(session.conversation.id)
            .toolbar {
                if !isSubagent {
                    ToolbarItem(placement: .topBarTrailing) {
                        ModelMenu(session: session, chooseModel: { choosingModel = true }, onError: { session.notice = $0 })
                    }
                }
                if !session.subagents.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        SubagentsButton(working: session.subagents.count(where: session.isWorking)) { showsSubagents = true }
                    }
                }
            }
            .sheet(isPresented: $showsSubagents) {
                SubagentsView(agents: session.subagents.map { SubagentItem($0, in: session) }) { agent in
                    if let id = UUID(uuidString: agent.id) { openSubagent(id) }
                }
            }
            .sheet(isPresented: $choosingModel) {
                ModelPickerView(session: session)
            }
            // Manual review: the action the agent waits to run.
            .onChange(of: session.pendingApproval?.id) { approvals.update(for: session) }
            .onAppear { approvals.update(for: session) }
            // The chat's info is pushed over it, and the agent can still ask there.
            .onDisappear { if !showsInfo { approvals.hide() } }
            .alert("Couldn't Send", isPresented: Binding(get: { session.notice != nil }, set: { if !$0 { session.notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(session.notice ?? "")
            }
    }
}

/// Chatkit's chat screen, whose title opens the chat's info. The adapter is made once for the chat; the state it
/// sets lives as long as this view does.
private struct AgentChatScreen: View {
    let session: AgentSession
    @Binding var showsInfo: Bool
    @StateObject private var viewModel: AdapterChatViewModel<AgentChatAdapter>
    /// The message an image on the info screen goes to, once the chat is back on screen.
    @State private var messageToShow: String?

    init(session: AgentSession, app: AppModel, isReadOnly: Bool, showsInfo: Binding<Bool>, openFork: @escaping (UUID) -> Void) {
        self.session = session
        _showsInfo = showsInfo
        _viewModel = StateObject(wrappedValue: AdapterChatViewModel(adapter: AgentChatAdapter(session: session, app: app, isReadOnly: isReadOnly, openFork: openFork), accountId: AgentChatView.accountId))
    }

    var body: some View {
        ChatView(viewModel: viewModel, onTitleTap: { showsInfo = true }, keepsConnection: showsInfo)
            .navigationDestination(isPresented: $showsInfo) {
                ChatInfoView(session: session) { id in
                    messageToShow = id
                    showsInfo = false
                }
                .onDisappear(perform: showMessage)
            }
    }

    private func showMessage() {
        guard let id = messageToShow else { return }
        messageToShow = nil
        Task { await viewModel.jump(to: id) }
    }
}

/// The brain at the top right: the recent models across accounts, every model, and how hard the model thinks when
/// it can. A choice applies to this chat and the ones started after it; other chats keep their model. The ring around
/// it is how much of the model's context the chat takes.
struct ModelMenu: View {
    @Environment(AppModel.self) private var app
    let session: AgentSession
    let chooseModel: () -> Void
    let onError: (String) -> Void

    var body: some View {
        let settings = session.settings
        Menu {
            Section {
                ForEach(menuModels, id: \.self) { choice in
                    Button {
                        select(choice)
                    } label: {
                        let selected = choice.isSameModel(as: settings.currentChoice)
                        if selected {
                            // A text check, so it sits after the name: a menu puts a label's image first and drops inline images.
                            Text("\(modelDisplayName(choice.modelId))  ✓")
                        } else {
                            Text(modelDisplayName(choice.modelId))
                        }
                        Text(subtitle(for: choice))
                    }
                }
            } header: {
                if !settings.modelId.isEmpty {
                    Text(settings.usesOnDeviceModel ? modelDisplayName(settings.modelId) : settings.modelId)
                }
            }
            Button("Choose Model…", systemImage: "magnifyingglass", action: chooseModel)
            if settings.reasoning, !settings.usesOnDeviceModel {
                Picker("Thinking", systemImage: "brain", selection: Binding(get: { settings.thinkingLevel }, set: setThinking)) {
                    ForEach(ThinkingLevel.allCases, id: \.self) { level in
                        Text(level.rawValue.capitalized).tag(level)
                    }
                }
                .pickerStyle(.menu)
            }
            if session.contextTokens > 0 {
                Section { Text(contextText) }
            }
        } label: {
            Image(systemName: "brain")
        }
        .overlay {
            ContextRing(fraction: contextFraction)
        }
        .accessibilityLabel("Model")
        .accessibilityValue(session.contextTokens > 0 ? contextText : "")
    }

    private var contextFraction: Double {
        min(1, Double(session.contextTokens) / Double(session.settings.effectiveContextWindow))
    }

    /// "Context: 84K of 200K", with "~" when nobody says how much the model holds and a size is assumed.
    private var contextText: String {
        let settings = session.settings
        let known = settings.usesOnDeviceModel || settings.contextWindow != nil
        func short(_ tokens: Int) -> String { tokens.formatted(.number.notation(.compactName)) }
        return "Context: \(short(session.contextTokens)) of \(known ? "" : "~")\(short(settings.effectiveContextWindow))"
    }

    /// The recent models, plus the on-device one once it's downloaded, whatever the On-Device Model setting.
    private var menuModels: [ModelChoice] {
        var models = session.settings.menuModels
        if app.onDeviceModel.state == .ready, !models.contains(where: { OnDeviceModel.isOnDevice($0.modelId) }) {
            models.append(ModelChoice(account: session.settings.account, modelId: OnDeviceModel.current.modelId, reasoning: false, acceptsImages: false))
        }
        // A removed account's models can't be used.
        return models.filter { OnDeviceModel.isOnDevice($0.modelId) || app.accounts.contains($0.account) }
    }

    /// The account, and the full id where the name shortens it.
    private func subtitle(for choice: ModelChoice) -> String {
        if OnDeviceModel.isOnDevice(choice.modelId) { return "On This iPhone" }
        let account = session.settings.name(of: choice.account)
        return modelDisplayName(choice.modelId) == choice.modelId ? account : "\(account) · \(choice.modelId)"
    }

    private func select(_ choice: ModelChoice) {
        do {
            if OnDeviceModel.isOnDevice(choice.modelId) {
                try app.selectOnDeviceModel(in: session)
            } else {
                try app.selectRecentModel(choice, in: session)
            }
        } catch {
            onError("Couldn't switch models: \(error.localizedDescription)")
        }
    }

    private func setThinking(_ level: ThinkingLevel) {
        do {
            try app.setThinkingLevel(level, in: session)
        } catch {
            onError("Couldn't save: \(error.localizedDescription)")
        }
    }
}

/// How full the model's context is, as an arc just inside the edge of a bar button: only the used part is drawn. Nothing shows for an empty chat.
private struct ContextRing: View {
    let fraction: Double

    private static let size: CGFloat = 38
    private static let width: CGFloat = 2.5

    var body: some View {
        if fraction > 0 {
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(.tint, style: StrokeStyle(lineWidth: Self.width, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: Self.size, height: Self.size)
                .animation(.smooth, value: fraction)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
#endif
