// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// Where models come from, for the picker's filter pills.
private enum ModelSource: Hashable {
    case onDevice
    case account(ModelAccount)
}

/// Every model each account lists, searchable and narrowed to some accounts with pills under the field, for the model
/// menu's "Choose Model…" and the model that reviews actions. Thinking and images follow what the chosen model
/// supports.
struct ModelPickerView: View {
    /// Choosing the model that reviews actions rather than the chats' model: what to do with the choice, nil for the
    /// default. The on-device model isn't offered, since it's too small to judge them.
    private let chooseReviewModel: ((ModelChoice?) throws -> Void)?
    /// The chat whose model is chosen; nil chooses only the one new chats start with.
    private let session: AgentSession?
    /// The model with the check mark when choosing the review model.
    private let reviewModel: ModelChoice?
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var models: [ModelAccount: [ListedModel]] = [:]
    @State private var loadErrors: [ModelAccount: String] = [:]
    @State private var catalog: ModelCatalog?
    @State private var query = ""
    @State private var sources: Set<ModelSource> = []
    @State private var loading = true
    @State private var selecting: String?
    @State private var selectError: String?

    /// Chooses a chat's model, which new chats then start with too.
    init(session: AgentSession? = nil) {
        self.session = session
        chooseReviewModel = nil
        reviewModel = nil
    }

    /// Chooses the model that reviews actions.
    init(reviewModel: ModelChoice?, choose: @escaping (ModelChoice?) throws -> Void) {
        session = nil
        chooseReviewModel = choose
        self.reviewModel = reviewModel
    }

    /// The settings whose model is the chosen one.
    private var chosen: ModelSettings { session?.settings ?? app.settings }

    private var offersOnDevice: Bool { OnDevice.isSupported && chooseReviewModel == nil }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func matches(on account: ModelAccount) -> [ListedModel] {
        let listed = models[account] ?? []
        guard !trimmedQuery.isEmpty else { return listed }
        return listed.filter { $0.id.localizedCaseInsensitiveContains(trimmedQuery) }
    }

    /// The usable accounts, the chosen model's first.
    private var accounts: [ModelAccount] {
        let usable = app.accounts.filter(app.isUsable)
        return usable.filter { $0 == chosen.account } + usable.filter { $0 != chosen.account }
    }

    /// The sources the pills offer: this iPhone where it can run the model, then the accounts.
    private var allSources: [ModelSource] {
        (offersOnDevice ? [.onDevice] : []) + accounts.map { .account($0) }
    }

    /// Whether a source's models show: every source's while no pill is selected.
    private func shows(_ source: ModelSource) -> Bool {
        sources.isEmpty || sources.contains(source)
    }

    private var showsOnDevice: Bool {
        offersOnDevice && shows(.onDevice) && (trimmedQuery.isEmpty || OnDevice.model.name.localizedCaseInsensitiveContains(trimmedQuery))
    }

    private var shownAccounts: [ModelAccount] {
        accounts.filter { shows(.account($0)) }
    }

    private var hasResults: Bool {
        showsOnDevice || shownAccounts.contains { !matches(on: $0).isEmpty || loadErrors[$0] != nil }
    }

    var body: some View {
        NavigationStack {
            List {
                if allSources.count > 1 {
                    // A header rather than a row, which the inset-grouped card clipped at its edge; out by the
                    // header's inset, so the pills scroll to the screen's edges and line up with the search field.
                    Section {} header: {
                        FilterPillBar(selection: $sources) {
                            ForEach(allSources, id: \.self) { source in
                                FilterPill(filter: source, selection: $sources) {
                                    Text(name(of: source))
                                }
                            }
                        }
                        .textCase(nil)
                        .padding(.horizontal, -16)
                    }
                    .listSectionSpacing(.compact)
                }
                if let selectError {
                    Section {
                        Text(selectError).foregroundStyle(.red)
                    }
                }
                if let chooseReviewModel, trimmedQuery.isEmpty {
                    defaultReviewSection(chooseReviewModel)
                }
                if showsOnDevice {
                    onDeviceSection
                }
                ForEach(shownAccounts) { account in
                    let listed = matches(on: account)
                    if !listed.isEmpty || loadErrors[account] != nil {
                        Section {
                            if let error = loadErrors[account] {
                                Text(error).foregroundStyle(.red)
                            }
                            ForEach(listed, id: \.id) { model in
                                row(model, on: account)
                            }
                        } header: {
                            Text(app.settings.name(of: account))
                        }
                    }
                }
            }
            .overlay {
                if loading {
                    ProgressView()
                } else if accounts.isEmpty, !offersOnDevice, chooseReviewModel == nil {
                    ContentUnavailableView("No Accounts", systemImage: "person.crop.circle.badge.plus", description: Text("Add an account in Settings to choose its models."))
                } else if !trimmedQuery.isEmpty, !hasResults {
                    ContentUnavailableView.search(text: trimmedQuery)
                }
            }
            .searchField(text: $query, prompt: "Search", alwaysShown: true)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    private func name(of source: ModelSource) -> String {
        switch source {
        case .onDevice: "This \(deviceName)"
        case let .account(account): app.settings.name(of: account)
        }
    }

    private func row(_ model: ListedModel, on account: ModelAccount) -> some View {
        let choice = model.choice(on: account, catalog: catalog?.entry(provider: ModelCatalog.provider(for: account, settings: app.settings), modelId: model.id))
        let selected = if chooseReviewModel != nil {
            reviewModel?.isSameModel(as: choice) == true
        } else {
            !chosen.usesOnDeviceModel && chosen.account == account && chosen.modelId == model.id
        }
        return Button {
            select(model, on: account)
        } label: {
            ModelRowLabel(
                name: shortModelName(model.id), detail: shortModelName(model.id) != model.id ? model.id : nil,
                reasoning: choice.reasoning, acceptsImages: choice.acceptsImages, selected: selected,
                busy: selecting == model.id)
        }
        .disabled(selecting != nil)
    }

    /// No model of its own for reviews.
    private func defaultReviewSection(_ choose: @escaping (ModelChoice?) throws -> Void) -> some View {
        Section {
            Button {
                do {
                    try choose(nil)
                    dismiss()
                } catch {
                    selectError = "Couldn't save: \(error.localizedDescription)"
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Default").foregroundStyle(Color.primary)
                        Text("The model each chat uses")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    if reviewModel == nil {
                        Image(systemName: "checkmark").foregroundStyle(.tint)
                    }
                }
            }
            .disabled(selecting != nil)
        }
    }

    /// The downloaded model, offered whatever the On-Device Model setting says.
    private var onDeviceSection: some View {
        let ready = app.onDeviceModel.state == .ready
        return Section {
            Button {
                do {
                    try app.selectOnDeviceModel(in: session)
                    dismiss()
                } catch {
                    selectError = "Couldn't switch models: \(error.localizedDescription)"
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OnDevice.model.name)
                            .foregroundStyle(ready ? Color.primary : Color.secondary)
                        Text(ready ? "Runs on this \(deviceName), also offline" : "Download it in Settings → On-Device Model")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    if chosen.usesOnDeviceModel {
                        Image(systemName: "checkmark")
                            .foregroundStyle(.tint)
                    }
                }
            }
            .disabled(!ready)
        } header: {
            Text("On This \(deviceName)")
        }
    }

    /// Lists every account's models at once; the catalog marks plain lists' models with what they support.
    private func load() async {
        loading = true
        defer { loading = false }
        // Started together, so the lists load at once.
        let app = app
        let loads = accounts.map { account in (account, Task { try await app.models(on: account) }) }
        for (account, load) in loads {
            do {
                let listed = try await load.value
                models[account] = listed
                if listed.isEmpty { loadErrors[account] = "The server listed no models." }
            } catch {
                loadErrors[account] = "Couldn't load the models: \(error.localizedDescription)"
            }
        }
        // Only for the icons; choosing a model fetches it again and says when it can't.
        catalog = try? await app.modelCatalog()
    }

    private func select(_ model: ListedModel, on account: ModelAccount) {
        selecting = model.id
        selectError = nil
        Task {
            defer { selecting = nil }
            do {
                let listed = models[account]?.first { $0.id == model.id } ?? model
                let choice = try await app.choice(for: listed, on: account)
                if let chooseReviewModel {
                    try chooseReviewModel(choice)
                } else {
                    try app.selectModel(choice, in: session)
                }
                dismiss()
            } catch {
                selectError = "Couldn't check what \(model.id) supports: \(error.localizedDescription)"
            }
        }
    }
}
/// A model in a Choose Model… list: its name, the full id or other detail under it, and what it supports, so it's
/// clear before choosing. Shared by the lists for chats here and on computers.
struct ModelRowLabel: View {
    let name: String
    var detail: String?
    var reasoning = false
    var acceptsImages = false
    var selected = false
    var busy = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                // Explicit colors: inside a button label, `.primary` takes the tint.
                Text(name)
                    .foregroundStyle(Color.primary)
                if let detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                }
            }
            Spacer()
            if busy {
                ProgressView()
            } else {
                if reasoning {
                    Image(systemName: "brain").foregroundStyle(Color.secondary).accessibilityLabel("Thinks")
                }
                if acceptsImages {
                    Image(systemName: "photo").foregroundStyle(Color.secondary).accessibilityLabel("Sees images")
                }
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
        }
    }
}
#endif
