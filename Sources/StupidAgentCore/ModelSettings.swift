import Foundation
import PiAI
import PiAgent
import PiTools

/// Where the models come from: an account the user signs in to, or a server and key they set up themselves.
public enum ModelAccount: String, CaseIterable, Codable, Sendable, Identifiable {
    /// Sign in with ChatGPT: the user's ChatGPT plan, through the Responses API.
    case chatGPT
    /// OpenRouter's OAuth: an API key on the user's OpenRouter account.
    case openRouter
    /// A provider preset or any OpenAI-compatible server, with a pasted key.
    case custom

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .chatGPT: "ChatGPT"
        case .openRouter: "OpenRouter"
        case .custom: "Custom"
        }
    }

    /// The provider id swift pi sees for the signed-in accounts.
    public var providerId: String {
        switch self {
        case .chatGPT: "chatgpt"
        case .openRouter: "openrouter"
        case .custom: "custom"
        }
    }
}

/// A model chosen on one account, kept while another account is in use.
public struct AccountModel: Codable, Hashable, Sendable {
    public var modelId: String
    public var recentModelIds: [String]
    public var reasoning: Bool
    public var acceptsImages: Bool
}

/// A server people commonly bring their own key for. `custom` is any other OpenAI-compatible server.
public enum ProviderPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case openAI
    case anthropic
    case openRouter
    case groq
    case deepSeek
    case ollama
    case lmStudio
    case custom

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .openRouter: "OpenRouter"
        case .groq: "Groq"
        case .deepSeek: "DeepSeek"
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .custom: "Custom"
        }
    }

    /// The default base URL; for local servers, the computer's address must replace `localhost` on a phone.
    public var baseURL: String {
        switch self {
        case .openAI: "https://api.openai.com/v1"
        case .anthropic: AnthropicMessages.defaultBaseURL
        case .openRouter: "https://openrouter.ai/api/v1"
        case .groq: "https://api.groq.com/openai/v1"
        case .deepSeek: "https://api.deepseek.com/v1"
        case .ollama: "http://localhost:11434/v1"
        case .lmStudio: "http://localhost:1234/v1"
        case .custom: ""
        }
    }

    /// The wire API: the Claude Messages API for Anthropic, Chat Completions for every other server.
    public var api: String {
        self == .anthropic ? AnthropicMessages.api : OpenAICompletions.api
    }

    /// The model the keyboard and titles use when none is set; nil uses the chat model.
    public var fastModelId: String? {
        switch self {
        case .openRouter: KeyboardAssistant.defaultOpenRouterModel
        case .anthropic: "claude-haiku-5-5"
        default: nil
        }
    }

    /// Headers that carry the key on `GET /models`, where the server doesn't take a bearer token.
    public func modelListHeaders(apiKey: String?) -> [String: String]? {
        guard self == .anthropic else { return nil }
        var headers = ["anthropic-version": AnthropicMessages.apiVersion]
        if let apiKey, !apiKey.isEmpty { headers["x-api-key"] = apiKey }
        return headers
    }

    /// The provider id swift pi uses for compatibility detection.
    public var providerId: String {
        switch self {
        case .openAI: "openai"
        case .anthropic: "anthropic"
        case .openRouter: "openrouter"
        case .groq: "groq"
        case .deepSeek: "deepseek"
        case .ollama: "ollama"
        case .lmStudio: "lmstudio"
        case .custom: "custom"
        }
    }

    public var needsAPIKey: Bool {
        switch self {
        // A custom server may be local or keyless; it answers 401 if it wants one.
        case .ollama, .lmStudio, .custom: false
        default: true
        }
    }
}

/// The model the user brought: where it is and how to talk to it. The API key is stored apart, in the Keychain.
public struct ModelSettings: Codable, Hashable, Sendable {
    public var account: ModelAccount
    /// The server for the custom account.
    public var preset: ProviderPreset
    public var baseURL: String
    public var modelId: String
    /// Whether the model reasons, so a thinking level is sent.
    public var reasoning: Bool
    public var thinkingLevel: ThinkingLevel
    /// Whether the model takes images, so images the agent reads are attached.
    public var acceptsImages: Bool
    /// Whether the agent asks before it creates or changes a file.
    public var confirmFileChanges: Bool
    /// Whether the agent asks before each run of code on the device (the `ios` tool). Off: runs go ahead.
    public var confirmScriptRuns: Bool
    /// Whether the agent remembers across conversations (`memory/`). Off: it neither reads nor writes memories.
    public var saveMemories: Bool
    /// Whether the agent can read and write files in other apps' containers.
    public var allowOtherApps: Bool
    /// Models chosen before, most recent first, for the composer's model menu.
    public var recentModelIds: [String]
    /// Where the web_search tool searches.
    public var webSearchProvider: WebSearchProvider
    /// The model the keyboard assistant uses on the same server; empty uses the preset's fast model, else `modelId`.
    public var assistantModelId: String
    /// Each other account's model, restored when it's chosen again.
    public var otherAccountModels: [ModelAccount: AccountModel]
    /// When conversations and the Action Button use the downloaded on-device model. The keyboard can't run it.
    public var onDeviceModelUse: OnDeviceModelUse

    /// How many models the model menu keeps.
    public static let recentLimit = 6

    public init(
        account: ModelAccount = .openRouter,
        preset: ProviderPreset = .openRouter,
        baseURL: String? = nil,
        modelId: String = "",
        reasoning: Bool = false,
        thinkingLevel: ThinkingLevel = .medium,
        acceptsImages: Bool = false,
        confirmFileChanges: Bool = true,
        confirmScriptRuns: Bool = false,
        saveMemories: Bool = true,
        allowOtherApps: Bool = false,
        recentModelIds: [String] = [],
        webSearchProvider: WebSearchProvider = .exa,
        assistantModelId: String = "",
        otherAccountModels: [ModelAccount: AccountModel] = [:],
        onDeviceModelUse: OnDeviceModelUse = .whenOffline
    ) {
        self.account = account
        self.preset = preset
        self.baseURL = baseURL ?? preset.baseURL
        self.modelId = modelId
        self.reasoning = reasoning
        self.thinkingLevel = thinkingLevel
        self.acceptsImages = acceptsImages
        self.confirmFileChanges = confirmFileChanges
        self.confirmScriptRuns = confirmScriptRuns
        self.saveMemories = saveMemories
        self.allowOtherApps = allowOtherApps
        self.recentModelIds = recentModelIds
        self.webSearchProvider = webSearchProvider
        self.assistantModelId = assistantModelId
        self.otherAccountModels = otherAccountModels
        self.onDeviceModelUse = onDeviceModelUse
    }

    private enum CodingKeys: String, CodingKey {
        case account, otherAccountModels, preset, baseURL, modelId, reasoning, thinkingLevel, acceptsImages, confirmFileChanges, confirmScriptRuns, saveMemories, allowOtherApps, recentModelIds, webSearchProvider, assistantModelId, onDeviceModelUse
    }

    // Settings saved before a field existed decode with its default, so an update keeps them.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let preset = try container.decode(ProviderPreset.self, forKey: .preset)
        self.init(
            // Settings from before accounts existed are a custom server and key.
            account: try container.decodeIfPresent(ModelAccount.self, forKey: .account) ?? .custom,
            preset: preset,
            baseURL: try container.decodeIfPresent(String.self, forKey: .baseURL),
            modelId: try container.decodeIfPresent(String.self, forKey: .modelId) ?? "",
            reasoning: try container.decodeIfPresent(Bool.self, forKey: .reasoning) ?? false,
            thinkingLevel: try container.decodeIfPresent(ThinkingLevel.self, forKey: .thinkingLevel) ?? .medium,
            acceptsImages: try container.decodeIfPresent(Bool.self, forKey: .acceptsImages) ?? false,
            confirmFileChanges: try container.decodeIfPresent(Bool.self, forKey: .confirmFileChanges) ?? true,
            confirmScriptRuns: try container.decodeIfPresent(Bool.self, forKey: .confirmScriptRuns) ?? false,
            saveMemories: try container.decodeIfPresent(Bool.self, forKey: .saveMemories) ?? true,
            allowOtherApps: try container.decodeIfPresent(Bool.self, forKey: .allowOtherApps) ?? false,
            recentModelIds: try container.decodeIfPresent([String].self, forKey: .recentModelIds) ?? [],
            webSearchProvider: try container.decodeIfPresent(WebSearchProvider.self, forKey: .webSearchProvider) ?? .exa,
            assistantModelId: try container.decodeIfPresent(String.self, forKey: .assistantModelId) ?? "",
            otherAccountModels: try container.decodeIfPresent([ModelAccount: AccountModel].self, forKey: .otherAccountModels) ?? [:],
            onDeviceModelUse: try container.decodeIfPresent(OnDeviceModelUse.self, forKey: .onDeviceModelUse) ?? .whenOffline
        )
    }

    /// Switches accounts, keeping the model chosen on the one being left and restoring the one chosen before on the
    /// new one. An account used for the first time starts with its defaults.
    public mutating func switchAccount(to account: ModelAccount) {
        guard account != self.account else { return }
        otherAccountModels[self.account] = AccountModel(modelId: modelId, recentModelIds: recentModelIds, reasoning: reasoning, acceptsImages: acceptsImages)
        self.account = account
        let restored = otherAccountModels.removeValue(forKey: account)
        modelId = restored?.modelId ?? ""
        recentModelIds = restored?.recentModelIds ?? []
        // GPT models on ChatGPT reason and see images; elsewhere it depends on the model.
        reasoning = restored?.reasoning ?? (account == .chatGPT)
        acceptsImages = restored?.acceptsImages ?? (account == .chatGPT)
        assistantModelId = ""
    }

    /// The base URL requests go to.
    public var resolvedBaseURL: String {
        switch account {
        case .chatGPT: ChatGPTAuth.baseURL
        case .openRouter: ProviderPreset.openRouter.baseURL
        case .custom: baseURL.trimmingCharacters(in: .whitespaces)
        }
    }

    /// The provider id swift pi uses for compatibility detection.
    public var providerId: String {
        account == .custom ? preset.providerId : account.providerId
    }

    /// Whether requests go through OpenRouter, which wants to know which app sends them.
    public var isOpenRouter: Bool {
        account == .openRouter || (account == .custom && preset == .openRouter)
    }

    /// A model on this account's server.
    func makeModel(id: String, reasoning: Bool, input: [InputModality]) -> Model {
        Model(
            id: id,
            api: account == .chatGPT ? OpenAIResponses.api : account == .custom ? preset.api : OpenAICompletions.api,
            provider: providerId,
            baseURL: resolvedBaseURL,
            reasoning: reasoning,
            input: input
        )
    }

    /// Switches to a model and puts it first among the recent ones.
    public mutating func select(modelId: String) {
        let id = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        // The model being left stays in the menu, even when it was set before recent models were kept.
        rememberModel()
        self.modelId = id
        rememberModel()
    }

    /// Puts the current model first among the recent ones, such as after it was set in Settings.
    public mutating func rememberModel() {
        let id = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        recentModelIds = Array(([id] + recentModelIds.filter { $0 != id }).prefix(Self.recentLimit))
    }

    /// The recent models with the current one among them, most recent first.
    public var menuModelIds: [String] {
        let current = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !current.isEmpty, !recentModelIds.contains(current) else { return recentModelIds }
        return [current] + recentModelIds
    }

    /// Whether enough is set to send a request. `hasCredential`: whether the account is signed in, or for the custom
    /// account whether a key is saved.
    public func isComplete(hasCredential: Bool) -> Bool {
        guard !modelId.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch account {
        case .chatGPT, .openRouter:
            return hasCredential
        case .custom:
            return URL(string: resolvedBaseURL)?.scheme?.hasPrefix("http") == true && (!preset.needsAPIKey || hasCredential)
        }
    }

    /// Whether conversations and the Action Button can send: the account is complete, or every request goes to the
    /// downloaded on-device model. The keyboard can't run that model, so it still needs the account.
    public func canSend(hasCredential: Bool, onDeviceModelDownloaded: Bool) -> Bool {
        if usesOnDeviceModel { return onDeviceModelDownloaded }
        return isComplete(hasCredential: hasCredential) || (onDeviceModelUse == .always && onDeviceModelDownloaded)
    }

    /// Whether the conversation model chosen in the model picker is the on-device one. It's used whatever
    /// `onDeviceModelUse` says.
    public var usesOnDeviceModel: Bool { modelId == OnDeviceModel.current.modelId }

    /// Whether a conversation or Action Button request goes to the on-device model: it's the chosen model, or the
    /// On-Device Model setting says so for this connection.
    public func routesToOnDevice(isOnline: Bool, isDownloaded: Bool) -> Bool {
        usesOnDeviceModel || onDeviceModelUse.usesOnDevice(isOnline: isOnline, isDownloaded: isDownloaded)
    }

    /// The keyboard assistant's model id: the one set for it, else the preset's fast model, else the chat model.
    public var resolvedAssistantModelId: String {
        let set = assistantModelId.trimmingCharacters(in: .whitespaces)
        if !set.isEmpty { return set }
        if isOpenRouter { return KeyboardAssistant.defaultOpenRouterModel }
        if account == .custom, let fast = preset.fastModelId { return fast }
        // The keyboard can't run the on-device model: it uses the most recent online one instead.
        if usesOnDeviceModel { return recentModelIds.first { !OnDeviceModel.isOnDevice($0) } ?? "" }
        return modelId.trimmingCharacters(in: .whitespaces)
    }

    /// The keyboard assistant's model: the same server, without thinking or images. On OpenRouter it is marked as
    /// reasoning so swift pi sends `reasoning: {effort: "none"}`; unmarked, nothing is sent and models that reason by
    /// default do (GPT-6 Luna took 2.8 s a request instead of 1.2 s).
    public var assistantModel: Model {
        makeModel(id: resolvedAssistantModelId, reasoning: isOpenRouter, input: [.text])
    }

    /// Headers every request to the server carries.
    public var requestHeaders: [String: String]? {
        guard isOpenRouter else { return nil }
        return ["HTTP-Referer": "https://stupidtech.net", "X-Title": "stupid agent"]
    }

    public var model: Model {
        makeModel(id: modelId.trimmingCharacters(in: .whitespaces), reasoning: reasoning, input: acceptsImages ? [.text, .image] : [.text])
    }
}

/// A model id's short name for tight spaces: what follows the vendor prefix (`openai/gpt-4o-mini` → `gpt-4o-mini`).
public func shortModelName(_ id: String) -> String {
    id.split(separator: "/").last.map(String.init) ?? id
}

/// The App Group the app shares with its keyboard. Its `Library/Caches` is reserved for `SandboxBridge`.
public let appGroupIdentifier = "group.net.stupidtech.StupidAgent"

/// Settings persisted in user defaults, keys and tokens in the Keychain.
public struct SettingsStore: Sendable {
    private static let settingsKey = "modelSettings"
    /// The custom account's key. Its name predates accounts, so existing keys stay where they are.
    private static let apiKeyAccount = "apiKey"
    private static let openRouterKeyAccount = "openRouterKey"
    private static let chatGPTTokensAccount = "chatGPTTokens"
    /// Not secrets: the install's host id and the client id ChatGPT issued to it, kept across sign-outs.
    private static let chatGPTHostIDKey = "chatGPTHostID"
    private static let chatGPTClientIDKey = "chatGPTClientID"
    public static let keychainService = "net.stupidtech.StupidAgent"

    // `UserDefaults` is thread-safe; it isn't marked Sendable.
    nonisolated(unsafe) private let defaults: UserDefaults
    private let keychain: Keychain
    /// Whether secrets live in user defaults instead of the Keychain: simulator builds are ad-hoc signed without
    /// Keychain access (errSecMissingEntitlement), and tests keep them out of the Mac's login Keychain. Device builds
    /// only ever use the Keychain.
    private let secretsInDefaults: Bool

    public init(defaults: UserDefaults, keychain: Keychain, secretsInDefaults: Bool = SettingsStore.isSimulator) {
        self.defaults = defaults
        self.keychain = keychain
        self.secretsInDefaults = secretsInDefaults
    }

    public static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    /// The store the app and the keyboard share: the App Group's user defaults and Keychain access group.
    public static func shared() throws -> SettingsStore {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier) else {
            throw AssistantError("The App Group \(appGroupIdentifier) isn't available; check the entitlements.")
        }
        return SettingsStore(defaults: defaults, keychain: Keychain(service: keychainService, accessGroup: appGroupIdentifier))
    }

    /// Moves settings and the key saved before they were shared (standard defaults, the app's own Keychain group) into
    /// this store. Does nothing once this store has settings.
    public func migrate(from legacyDefaults: UserDefaults = .standard, legacyKeychain: Keychain = Keychain(service: keychainService)) throws {
        guard defaults.data(forKey: Self.settingsKey) == nil, let data = legacyDefaults.data(forKey: Self.settingsKey) else { return }
        if secretsInDefaults {
            if let key = legacyDefaults.string(forKey: Self.simulatorKey(Self.apiKeyAccount)) {
                defaults.set(key, forKey: Self.simulatorKey(Self.apiKeyAccount))
            }
        } else if keychain.read(account: Self.apiKeyAccount) == nil, let key = legacyKeychain.read(account: Self.apiKeyAccount) {
            // Written before the old copy goes, so a failed write loses nothing.
            try keychain.write(key, account: Self.apiKeyAccount)
            if let group = keychain.accessGroup {
                try legacyKeychain.delete(account: Self.apiKeyAccount, exceptGroup: group)
            }
        }
        defaults.set(data, forKey: Self.settingsKey)
        legacyDefaults.removeObject(forKey: Self.settingsKey)
        legacyDefaults.removeObject(forKey: Self.simulatorKey(Self.apiKeyAccount))
    }

    public func load() -> ModelSettings {
        guard let data = defaults.data(forKey: Self.settingsKey),
              let settings = try? JSONDecoder().decode(ModelSettings.self, from: data) else { return ModelSettings() }
        return settings
    }

    public func save(_ settings: ModelSettings) throws {
        defaults.set(try JSONEncoder().encode(settings), forKey: Self.settingsKey)
    }

    // MARK: Keys and tokens

    /// The custom account's pasted key.
    public func apiKey() -> String? { secret(Self.apiKeyAccount) }

    public func setAPIKey(_ key: String?) throws { try setSecret(key, account: Self.apiKeyAccount) }

    /// The key OpenRouter issued when the user signed in.
    public func openRouterKey() -> String? { secret(Self.openRouterKeyAccount) }

    public func setOpenRouterKey(_ key: String?) throws { try setSecret(key, account: Self.openRouterKeyAccount) }

    public func chatGPTTokens() -> ChatGPTTokens? {
        guard let json = secret(Self.chatGPTTokensAccount) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(ChatGPTTokens.self, from: Data(json.utf8))
    }

    public func setChatGPTTokens(_ tokens: ChatGPTTokens?) throws {
        guard let tokens else { return try setSecret(nil, account: Self.chatGPTTokensAccount) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try setSecret(String(decoding: try encoder.encode(tokens), as: UTF8.self), account: Self.chatGPTTokensAccount)
        // The issued client id outlives the tokens: later sign-ins use it rather than registering again.
        defaults.set(tokens.clientID, forKey: Self.chatGPTClientIDKey)
    }

    /// The client id ChatGPT issued to this install, once it has signed in.
    public func chatGPTClientID() -> String? { defaults.string(forKey: Self.chatGPTClientIDKey) }

    /// This install's stable host id for Sign in with ChatGPT, made on first use.
    public func chatGPTHostID() -> String {
        if let id = defaults.string(forKey: Self.chatGPTHostIDKey) { return id }
        let id = ChatGPTAuth.makeHostID()
        defaults.set(id, forKey: Self.chatGPTHostIDKey)
        return id
    }

    /// Whether the account can send requests: signed in, or for the custom account a key is saved.
    public func hasCredential(for account: ModelAccount) -> Bool {
        switch account {
        case .chatGPT: chatGPTTokens() != nil
        case .openRouter: !(openRouterKey() ?? "").isEmpty
        case .custom: !(apiKey() ?? "").isEmpty
        }
    }

    private func secret(_ account: String) -> String? {
        secretsInDefaults ? defaults.string(forKey: Self.simulatorKey(account)) : keychain.read(account: account)
    }

    private func setSecret(_ value: String?, account: String) throws {
        if secretsInDefaults {
            defaults.set(value?.isEmpty == false ? value : nil, forKey: Self.simulatorKey(account))
        } else if let value, !value.isEmpty {
            try keychain.write(value, account: account)
        } else {
            try keychain.delete(account: account)
        }
    }

    /// The simulator's user-defaults key for a secret; the custom key's name predates the others.
    private static func simulatorKey(_ account: String) -> String {
        account == apiKeyAccount ? "simulatorAPIKey" : "simulator.\(account)"
    }
}

// MARK: - Credentials per request

/// Supplies each request's bearer for the account in use: a saved key, or a ChatGPT access token refreshed shortly
/// before it expires. One per process; refreshes are serialized because ChatGPT's refresh tokens rotate.
public actor Credentials {
    private let store: SettingsStore
    private let session: URLSession
    private var refreshing: Task<ChatGPTTokens, Error>?

    public init(store: SettingsStore, session: URLSession = .shared) {
        self.store = store
        self.session = session
    }

    /// The bearer for `account`, or nil for a custom server without a key.
    public func bearer(for account: ModelAccount) async throws -> String? {
        switch account {
        case .custom:
            return store.apiKey()
        case .openRouter:
            guard let key = store.openRouterKey(), !key.isEmpty else { throw AssistantError("Sign in to OpenRouter in Settings.") }
            return key
        case .chatGPT:
            return try await chatGPTAccessToken()
        }
    }

    private func chatGPTAccessToken() async throws -> String {
        if let refreshing { return try await refreshing.value.accessToken }
        // Read every time: the keyboard and the app share the tokens, and either may have refreshed them.
        guard let tokens = store.chatGPTTokens() else { throw AssistantError("Sign in with ChatGPT in Settings.") }
        guard tokens.needsRefresh() else { return tokens.accessToken }
        let store = store
        let session = session
        let task = Task {
            do {
                let fresh = try await ChatGPTAuth.refresh(tokens, session: session)
                try store.setChatGPTTokens(fresh)
                return fresh
            } catch let error as OAuthError where error.code.map(ChatGPTAuth.signInAgainCodes.contains) == true {
                // The session is over: the saved tokens are useless, and keeping them would hide that.
                try? store.setChatGPTTokens(nil)
                throw AssistantError("Your ChatGPT session ended. Sign in with ChatGPT again in Settings.")
            }
        }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value.accessToken
    }
}

/// Wraps a stream function so each request carries the current account's bearer, read when the request starts. On
/// ChatGPT it also drops the request fields Sign in with ChatGPT rejects (`temperature`, `max_output_tokens`).
public func authorizing(_ base: @escaping StreamFunction = defaultStreamFunction, credentials: Credentials, account: @escaping @Sendable () -> ModelAccount) -> StreamFunction {
    { model, context, options in
        var options = options
        let account = account()
        do {
            if let bearer = try await credentials.bearer(for: account) {
                options.apiKey = bearer
            }
        } catch {
            let stream = AssistantMessageEventStream()
            stream.push(.error(reason: .error, error: AssistantMessage(
                api: model.api, provider: model.provider, model: model.id, stopReason: .error, errorMessage: error.localizedDescription
            )))
            stream.end()
            return stream
        }
        if account == .chatGPT {
            options.temperature = nil
            options.maxTokens = nil
        }
        return await base(model, context, options)
    }
}

// MARK: - Model lists

/// The model ids the account offers. ChatGPT lists the models on the user's plan (`visibility == "list"`, by `slug`);
/// other servers list `GET {baseURL}/models`.
public func fetchModelIds(settings: ModelSettings, bearer: String?, session: URLSession = .shared) async throws -> [String] {
    let headers = settings.account == .custom ? settings.preset.modelListHeaders(apiKey: bearer) : nil
    let json = try await fetchModelList(baseURL: settings.resolvedBaseURL, apiKey: headers == nil ? bearer : nil, headers: headers, session: session)
    let items = json["data"]?.arrayValue ?? json["models"]?.arrayValue ?? []
    let ids: [String]
    if settings.account == .chatGPT {
        ids = items.compactMap { item in
            if let visibility = item["visibility"]?.stringValue, visibility != "list" { return nil }
            return item["slug"]?.stringValue ?? item["id"]?.stringValue
        }
    } else {
        ids = items.compactMap { $0["id"]?.stringValue }
    }
    return ids.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
}

/// The model ids a server lists at `GET {baseURL}/models`.
public func fetchModelIds(baseURL: String, apiKey: String?, session: URLSession = .shared) async throws -> [String] {
    let json = try await fetchModelList(baseURL: baseURL, apiKey: apiKey, headers: nil, session: session)
    let ids = (json["data"]?.arrayValue ?? json["models"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }
    return ids.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
}

private func fetchModelList(baseURL: String, apiKey: String?, headers: [String: String]?, session: URLSession) async throws -> JSONValue {
    var base = baseURL.trimmingCharacters(in: .whitespaces)
    while base.hasSuffix("/") { base.removeLast() }
    guard let url = URL(string: base + "/models") else { throw URLError(.badURL) }
    var request = URLRequest(url: url)
    request.timeoutInterval = 20
    if let apiKey, !apiKey.isEmpty {
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    }
    for (name, value) in headers ?? [:] {
        request.setValue(value, forHTTPHeaderField: name)
    }
    let (data, response) = try await session.data(for: request)
    if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
        throw ModelListError(status: http.statusCode)
    }
    return try JSONValue.parse(String(decoding: data, as: UTF8.self))
}

public struct ModelListError: Error, LocalizedError {
    public let status: Int
    public var errorDescription: String? { "The server answered \(status) when listing models." }
}
