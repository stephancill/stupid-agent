import CryptoKit
import Foundation
import PiAI
import PiAgent
import PiTools

/// Where a model comes from: an account the user signs in to, or a server and key they added.
public enum ModelAccount: Hashable, Sendable, Identifiable, Codable {
    /// Sign in with ChatGPT: the user's ChatGPT plan, through the Responses API.
    case chatGPT
    /// OpenRouter's OAuth: an API key on the user's OpenRouter account.
    case openRouter
    /// OpenCode's console sign-in: the user's OpenCode Go subscription, with a refreshed access token.
    case openCodeGo
    /// A server the user added (`ServerAccount`), by its id.
    case server(String)

    /// The server account saved before accounts were a list: its key stays where it was.
    public static let legacyServerId = "custom"

    public var id: String { stringValue }

    /// The provider id swift pi sees for the signed-in accounts.
    public var providerId: String {
        switch self {
        case .chatGPT: "chatgpt"
        case .openRouter: "openrouter"
        case .openCodeGo: "opencode-go"
        case .server: "custom"
        }
    }

    /// Saved as a string: `chatGPT`, `openRouter`, `openCodeGo`, `custom` (the legacy server) or `server:<id>`.
    private var stringValue: String {
        switch self {
        case .chatGPT: "chatGPT"
        case .openRouter: "openRouter"
        case .openCodeGo: "openCodeGo"
        case let .server(id): id == Self.legacyServerId ? Self.legacyServerId : "server:\(id)"
        }
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        switch value {
        case "chatGPT": self = .chatGPT
        case "openRouter": self = .openRouter
        case "openCodeGo": self = .openCodeGo
        case Self.legacyServerId: self = .server(Self.legacyServerId)
        case _ where value.hasPrefix("server:"): self = .server(String(value.dropFirst("server:".count)))
        default: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown account \(value)"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(stringValue)
    }
}

/// A server the user added with its base URL; its key, if any, is in the Keychain.
public struct ServerAccount: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var preset: ProviderPreset
    public var baseURL: String

    public init(id: String = UUID().uuidString, preset: ProviderPreset, baseURL: String? = nil) {
        self.id = id
        self.preset = preset
        self.baseURL = baseURL ?? preset.baseURL
    }

    public var account: ModelAccount { .server(id) }

    /// The preset's name, or the host for any other server.
    public var name: String {
        guard preset == .custom else { return preset.name }
        return URL(string: baseURL)?.host() ?? "Server"
    }

    public var resolvedBaseURL: String { baseURL.trimmingCharacters(in: .whitespaces) }

    public var hasValidURL: Bool { URL(string: resolvedBaseURL)?.scheme?.hasPrefix("http") == true }
}

/// A model on an account, with what it was detected to support.
public struct ModelChoice: Codable, Hashable, Sendable {
    public var account: ModelAccount
    public var modelId: String
    public var reasoning: Bool
    public var acceptsImages: Bool
    /// Tokens the model takes in one request, where the model list or the catalog says; compaction works from it.
    public var contextWindow: Int?

    public init(account: ModelAccount, modelId: String, reasoning: Bool, acceptsImages: Bool, contextWindow: Int? = nil) {
        self.account = account
        self.modelId = modelId
        self.reasoning = reasoning
        self.acceptsImages = acceptsImages
        self.contextWindow = contextWindow
    }

    /// The same model, whatever was detected about it. The on-device model is the same whichever account was in use
    /// when it was chosen.
    public func isSameModel(as other: ModelChoice) -> Bool {
        modelId == other.modelId && (account == other.account || OnDeviceModel.isOnDevice(modelId))
    }
}

/// The model a chat uses and how hard it thinks. Kept with the chat, so switching models in one leaves the others alone.
public struct ChatModel: Codable, Hashable, Sendable {
    public var choice: ModelChoice
    public var thinkingLevel: ThinkingLevel

    public init(choice: ModelChoice, thinkingLevel: ThinkingLevel) {
        self.choice = choice
        self.thinkingLevel = thinkingLevel
    }
}

/// A server people commonly bring their own key for. `custom` is any other OpenAI-compatible server.
public enum ProviderPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case openAI
    case anthropic
    /// An OpenCode Go subscription, with a key from OpenCode's console.
    case openCodeGo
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
        case .openCodeGo: "OpenCode Go"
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
        // Every Go model is served on its Chat Completions endpoint, translated when the model speaks another API.
        case .openCodeGo: "https://opencode.ai/inference/go/openai/v1"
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
        case .openCodeGo: "deepseek-v4.1-flash"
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
        case .openCodeGo: "opencode-go"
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


/// The model the user brought: the accounts, the model chosen on one of them and how to talk to it. Keys and tokens
/// are stored apart, in the Keychain.
///
/// The saved settings hold the model chosen last, which new chats and the Action Button use. A chat's own settings are
/// these with its model in place (`applying(_:)`).
public struct ModelSettings: Codable, Hashable, Sendable {
    /// The account of the chosen model.
    public var account: ModelAccount
    /// The servers the user added. ChatGPT and OpenRouter are accounts while they're signed in.
    public var servers: [ServerAccount]
    public var modelId: String
    /// Whether the model reasons, so a thinking level is sent. Detected when the model is chosen.
    public var reasoning: Bool
    public var thinkingLevel: ThinkingLevel
    /// Whether the model takes images, so images the agent reads are attached. Detected when the model is chosen.
    public var acceptsImages: Bool
    /// Tokens the model takes in one request, detected when the model is chosen; nil when nobody says.
    public var contextWindow: Int?
    /// Whether the agent remembers across conversations (`memory/`). Off: it neither reads nor writes memories.
    public var saveMemories: Bool
    /// Models chosen before, most recent first, for the chat's model menu.
    public var recentModels: [ModelChoice]
    /// Where the web_search tool searches.
    public var webSearchProvider: WebSearchProvider
    /// The model the keyboard assistant uses on the same account; empty uses the preset's fast model, else `modelId`.
    public var assistantModelId: String
    /// When conversations and the Action Button use the downloaded on-device model. The keyboard can't run it.
    public var onDeviceModelUse: OnDeviceModelUse

    /// Who decides whether the agent's code, commands and changes to what steers it run.
    public var actionReview: ActionReviewMode
    /// The model that decides in automatic review, on any account; nil uses the chat's.
    public var reviewModel: ModelChoice?
    /// The model of chats saved before each kept its own: the one chosen when the app was updated.
    public var olderChatsModel: ChatModel?

    /// How many models the model menu keeps.
    public static let recentLimit = 6

    public init(
        account: ModelAccount = .openRouter,
        servers: [ServerAccount] = [],
        modelId: String = "",
        reasoning: Bool = false,
        thinkingLevel: ThinkingLevel = .medium,
        acceptsImages: Bool = false,
        contextWindow: Int? = nil,
        saveMemories: Bool = true,
        recentModels: [ModelChoice] = [],
        webSearchProvider: WebSearchProvider = .exa,
        assistantModelId: String = "",
        onDeviceModelUse: OnDeviceModelUse = .whenOffline,
        actionReview: ActionReviewMode = .automatic,
        reviewModel: ModelChoice? = nil,
        olderChatsModel: ChatModel? = nil
    ) {
        self.account = account
        self.servers = servers
        self.modelId = modelId
        self.reasoning = reasoning
        self.thinkingLevel = thinkingLevel
        self.acceptsImages = acceptsImages
        self.contextWindow = contextWindow
        self.saveMemories = saveMemories
        self.recentModels = recentModels
        self.webSearchProvider = webSearchProvider
        self.assistantModelId = assistantModelId
        self.onDeviceModelUse = onDeviceModelUse
        self.actionReview = actionReview
        self.reviewModel = reviewModel
        self.olderChatsModel = olderChatsModel
    }

    private enum CodingKeys: String, CodingKey {
        case account, servers, modelId, reasoning, thinkingLevel, acceptsImages, contextWindow, saveMemories, recentModels, webSearchProvider, assistantModelId, onDeviceModelUse, actionReview, reviewModel, olderChatsModel
        // Before accounts were a list: one server, and recent model ids per account.
        case preset, baseURL, recentModelIds, otherAccountModels
    }

    /// A model chosen on an account that wasn't in use, as saved before accounts were a list.
    private struct LegacyAccountModel: Decodable {
        var modelId: String
        var recentModelIds: [String]
        var reasoning: Bool
        var acceptsImages: Bool
    }

    /// `otherAccountModels` was a dictionary keyed by the account enum, which JSONEncoder writes as a flat array of
    /// keys and values (`["openRouter", {...}]`) rather than an object.
    private static func decodeLegacyAccountModels(_ container: KeyedDecodingContainer<CodingKeys>) throws -> [String: LegacyAccountModel] {
        guard container.contains(.otherAccountModels), try !container.decodeNil(forKey: .otherAccountModels) else { return [:] }
        if let object = try? container.decode([String: LegacyAccountModel].self, forKey: .otherAccountModels) { return object }
        var pairs = try container.nestedUnkeyedContainer(forKey: .otherAccountModels)
        var models: [String: LegacyAccountModel] = [:]
        while !pairs.isAtEnd {
            let key = try pairs.decode(String.self)
            models[key] = try pairs.decode(LegacyAccountModel.self)
        }
        return models
    }

    // Settings saved before a field existed decode with its default, so an update keeps them.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Settings from before accounts existed are a custom server and key.
        let account = try container.decodeIfPresent(ModelAccount.self, forKey: .account) ?? .server(ModelAccount.legacyServerId)
        let modelId = try container.decodeIfPresent(String.self, forKey: .modelId) ?? ""
        let reasoning = try container.decodeIfPresent(Bool.self, forKey: .reasoning) ?? false
        let acceptsImages = try container.decodeIfPresent(Bool.self, forKey: .acceptsImages) ?? false
        var servers = try container.decodeIfPresent([ServerAccount].self, forKey: .servers)
        var recentModels = try container.decodeIfPresent([ModelChoice].self, forKey: .recentModels)
        if servers == nil || recentModels == nil {
            // One server (the custom account), and each account's recent model ids.
            let legacyServer = ModelAccount.server(ModelAccount.legacyServerId)
            let others = try Self.decodeLegacyAccountModels(container)
            if servers == nil {
                if account == legacyServer || others["custom"] != nil, let preset = try container.decodeIfPresent(ProviderPreset.self, forKey: .preset) {
                    let baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL)
                    servers = [ServerAccount(id: ModelAccount.legacyServerId, preset: preset, baseURL: baseURL)]
                } else {
                    servers = []
                }
            }
            if recentModels == nil {
                // Only the chosen model's abilities were saved; the others are detected again when chosen.
                let current = (try container.decodeIfPresent([String].self, forKey: .recentModelIds) ?? []).map {
                    ModelChoice(account: account, modelId: $0, reasoning: $0 == modelId && reasoning, acceptsImages: $0 == modelId && acceptsImages)
                }
                let legacyAccounts: [String: ModelAccount] = ["chatGPT": .chatGPT, "openRouter": .openRouter, "custom": legacyServer]
                let other = others.sorted { $0.key < $1.key }.flatMap { key, saved -> [ModelChoice] in
                    guard let other = legacyAccounts[key] else { return [] }
                    return saved.recentModelIds.map {
                        ModelChoice(account: other, modelId: $0, reasoning: $0 == saved.modelId && saved.reasoning, acceptsImages: $0 == saved.modelId && saved.acceptsImages)
                    }
                }
                recentModels = Array((current + other).prefix(Self.recentLimit))
            }
        }
        self.init(
            account: account,
            servers: servers ?? [],
            modelId: modelId,
            reasoning: reasoning,
            thinkingLevel: try container.decodeIfPresent(ThinkingLevel.self, forKey: .thinkingLevel) ?? .medium,
            acceptsImages: acceptsImages,
            contextWindow: try container.decodeIfPresent(Int.self, forKey: .contextWindow),
            saveMemories: try container.decodeIfPresent(Bool.self, forKey: .saveMemories) ?? true,
            recentModels: recentModels ?? [],
            webSearchProvider: try container.decodeIfPresent(WebSearchProvider.self, forKey: .webSearchProvider) ?? .exa,
            assistantModelId: try container.decodeIfPresent(String.self, forKey: .assistantModelId) ?? "",
            onDeviceModelUse: try container.decodeIfPresent(OnDeviceModelUse.self, forKey: .onDeviceModelUse) ?? .whenOffline,
            actionReview: try container.decodeIfPresent(ActionReviewMode.self, forKey: .actionReview) ?? .automatic,
            reviewModel: try container.decodeIfPresent(ModelChoice.self, forKey: .reviewModel),
            olderChatsModel: try container.decodeIfPresent(ChatModel.self, forKey: .olderChatsModel)
        )
        // Saved before chats kept their model: every chat used this one.
        if !container.contains(.olderChatsModel) { olderChatsModel = chatModel }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(account, forKey: .account)
        try container.encode(servers, forKey: .servers)
        try container.encode(modelId, forKey: .modelId)
        try container.encode(reasoning, forKey: .reasoning)
        try container.encode(thinkingLevel, forKey: .thinkingLevel)
        try container.encode(acceptsImages, forKey: .acceptsImages)
        try container.encodeIfPresent(contextWindow, forKey: .contextWindow)
        try container.encode(saveMemories, forKey: .saveMemories)
        try container.encode(recentModels, forKey: .recentModels)
        try container.encode(webSearchProvider, forKey: .webSearchProvider)
        try container.encode(assistantModelId, forKey: .assistantModelId)
        try container.encode(onDeviceModelUse, forKey: .onDeviceModelUse)
        try container.encode(actionReview, forKey: .actionReview)
        try container.encodeIfPresent(reviewModel, forKey: .reviewModel)
        // Null when there's none: a missing key means the settings are from before it.
        try container.encode(olderChatsModel, forKey: .olderChatsModel)
    }

    // MARK: Accounts

    /// The server behind a server account, if it hasn't been removed.
    public func server(for account: ModelAccount) -> ServerAccount? {
        guard case let .server(id) = account else { return nil }
        return servers.first { $0.id == id }
    }

    /// The chosen model's server, when it's on one.
    public var currentServer: ServerAccount? { server(for: account) }

    /// An account's name: ChatGPT, OpenRouter, OpenCode Go or the server's.
    public func name(of account: ModelAccount) -> String {
        switch account {
        case .chatGPT: "ChatGPT"
        case .openRouter: "OpenRouter"
        case .openCodeGo: "OpenCode Go"
        case .server: server(for: account)?.name ?? "Removed Server"
        }
    }

    /// Forgets an account: its recent models go, and so do the chosen model and the review model when they were on it.
    public mutating func remove(account: ModelAccount) {
        if case let .server(id) = account { servers.removeAll { $0.id == id } }
        recentModels.removeAll { $0.account == account }
        if reviewModel?.account == account { reviewModel = nil }
        if self.account == account, !usesOnDeviceModel {
            modelId = ""
            reasoning = false
            acceptsImages = false
            contextWindow = nil
            assistantModelId = ""
        }
    }

    /// The base URL requests go to.
    public func baseURL(for account: ModelAccount) -> String {
        switch account {
        case .chatGPT: ChatGPTAuth.baseURL
        case .openRouter: ProviderPreset.openRouter.baseURL
        case .openCodeGo: ProviderPreset.openCodeGo.baseURL
        case .server: server(for: account)?.resolvedBaseURL ?? ""
        }
    }

    public var resolvedBaseURL: String { baseURL(for: account) }

    /// The provider id swift pi uses for compatibility detection.
    public func providerId(for account: ModelAccount) -> String {
        server(for: account)?.preset.providerId ?? account.providerId
    }

    public var providerId: String { providerId(for: account) }

    /// The service behind an account: the signed-in ones' presets, or the server's.
    public func preset(of account: ModelAccount) -> ProviderPreset? {
        switch account {
        case .chatGPT: nil
        case .openRouter: .openRouter
        case .openCodeGo: .openCodeGo
        case .server: server(for: account)?.preset
        }
    }

    /// Whether requests go through OpenRouter, which wants to know which app sends them.
    public var isOpenRouter: Bool { preset(of: account) == .openRouter }

    /// A model on this account's server.
    func makeModel(id: String, reasoning: Bool, input: [InputModality]) -> Model {
        Model(
            id: id,
            api: account == .chatGPT ? OpenAIResponses.api : preset(of: account)?.api ?? OpenAICompletions.api,
            provider: providerId,
            baseURL: resolvedBaseURL,
            reasoning: reasoning,
            input: input,
            contextWindow: effectiveContextWindow
        )
    }

    // MARK: The chosen model

    /// The chosen model with what it supports.
    public var currentChoice: ModelChoice {
        ModelChoice(account: account, modelId: modelId, reasoning: reasoning, acceptsImages: acceptsImages, contextWindow: contextWindow)
    }

    /// The chosen model as a chat keeps it; nil while none is chosen.
    public var chatModel: ChatModel? {
        guard !modelId.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return ChatModel(choice: currentChoice, thinkingLevel: thinkingLevel)
    }

    /// These settings with a chat's model as the chosen one; unchanged for a chat without one.
    public func applying(_ chatModel: ChatModel?) -> ModelSettings {
        guard let chatModel else { return self }
        // What it supports may have been detected again since the chat saved it.
        let choice = menuModels.first { $0.isSameModel(as: chatModel.choice) } ?? chatModel.choice
        var settings = self
        // As in `select`: the on-device model has no account, and the fast model was set for the chosen model's.
        if !OnDeviceModel.isOnDevice(choice.modelId), choice.account != account {
            settings.account = choice.account
            settings.assistantModelId = ""
        }
        settings.modelId = choice.modelId
        settings.reasoning = choice.reasoning
        settings.acceptsImages = choice.acceptsImages
        settings.contextWindow = choice.contextWindow
        settings.thinkingLevel = chatModel.thinkingLevel
        return settings
    }

    /// Switches to a model and puts it first among the recent ones.
    public mutating func select(_ choice: ModelChoice) {
        let id = choice.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        // The model being left stays in the menu.
        rememberModel()
        // The on-device model has no account: the account stays for the fast model and the keyboard.
        if !OnDeviceModel.isOnDevice(id) {
            // The fast model was set for the account being left.
            if choice.account != account { assistantModelId = "" }
            account = choice.account
        }
        modelId = id
        reasoning = choice.reasoning
        acceptsImages = choice.acceptsImages
        contextWindow = choice.contextWindow
        rememberModel()
    }

    /// Switches to the downloaded on-device model, keeping the account.
    public mutating func selectOnDeviceModel() {
        select(ModelChoice(account: account, modelId: OnDeviceModel.current.modelId, reasoning: false, acceptsImages: false))
    }

    /// Puts the chosen model first among the recent ones.
    public mutating func rememberModel() {
        let current = currentChoice
        guard !current.modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        recentModels = Array(([current] + recentModels.filter { !$0.isSameModel(as: current) }).prefix(Self.recentLimit))
    }

    /// Updates what a model was detected to support, wherever it's kept.
    public mutating func update(capabilitiesOf choice: ModelChoice) {
        if currentChoice.isSameModel(as: choice) {
            reasoning = choice.reasoning
            acceptsImages = choice.acceptsImages
            contextWindow = choice.contextWindow
        }
        recentModels = recentModels.map { $0.isSameModel(as: choice) ? choice : $0 }
        if reviewModel?.isSameModel(as: choice) == true { reviewModel = choice }
    }

    /// The recent models with the chosen one among them, most recent first.
    public var menuModels: [ModelChoice] {
        let current = currentChoice
        guard !current.modelId.trimmingCharacters(in: .whitespaces).isEmpty, !recentModels.contains(where: { $0.isSameModel(as: current) }) else { return recentModels }
        return [current] + recentModels
    }

    /// Whether enough is set to send a request. `hasCredential`: whether the account is signed in, or for a server
    /// whether a key is saved.
    public func isComplete(hasCredential: Bool) -> Bool {
        guard !modelId.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch account {
        case .chatGPT, .openRouter, .openCodeGo:
            return hasCredential
        case .server:
            guard let server = currentServer else { return false }
            return server.hasValidURL && (!server.preset.needsAPIKey || hasCredential)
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

    /// Tokens a request to the chosen model can hold: the on-device model's own window, else what was detected, else
    /// swift pi's default. A wrong guess is corrected by the provider's overflow error, which compacts and retries.
    public var effectiveContextWindow: Int {
        usesOnDeviceModel ? OnDeviceModel.current.contextWindow : contextWindow ?? Self.unknownContextWindow
    }

    public static let unknownContextWindow = 128_000

    /// The keyboard assistant's model id: the one set for it, else the preset's fast model, else the chat model.
    public var resolvedAssistantModelId: String {
        let set = assistantModelId.trimmingCharacters(in: .whitespaces)
        if !set.isEmpty { return set }
        if isOpenRouter { return KeyboardAssistant.defaultOpenRouterModel }
        if let fast = preset(of: account)?.fastModelId { return fast }
        // The keyboard can't run the on-device model: it uses the most recent online one on the same account instead.
        if usesOnDeviceModel {
            return recentModels.first { !OnDeviceModel.isOnDevice($0.modelId) && $0.account == account }?.modelId ?? ""
        }
        return modelId.trimmingCharacters(in: .whitespaces)
    }

    /// The keyboard assistant's model: the same server, without thinking or images. On OpenRouter it is marked as
    /// reasoning so swift pi sends `reasoning: {effort: "none"}`; unmarked, nothing is sent and models that reason by
    /// default do (GPT-6 Luna took 2.8 s a request instead of 1.2 s).
    public var assistantModel: Model {
        makeModel(id: resolvedAssistantModelId, reasoning: isOpenRouter, input: [.text])
    }

    /// These settings for the requests that review actions: the review model, or the chat's when none is set, as both
    /// the chosen and the fast model.
    public var reviewSettings: ModelSettings {
        var settings = self
        guard let reviewModel else {
            settings.assistantModelId = modelId
            return settings
        }
        settings.account = reviewModel.account
        settings.modelId = reviewModel.modelId
        settings.reasoning = reviewModel.reasoning
        settings.acceptsImages = reviewModel.acceptsImages
        settings.contextWindow = reviewModel.contextWindow
        settings.assistantModelId = reviewModel.modelId
        return settings
    }

    /// Headers every request to the server carries. `conversation` identifies the conversation a request belongs to:
    /// OpenCode Go routes and caches by it and refuses requests without one. Requests outside a conversation (the
    /// keyboard, the Action Button) pass a new id each.
    public func requestHeaders(conversation: UUID) -> [String: String]? {
        if isOpenRouter {
            return ["HTTP-Referer": "https://stupidtech.net", "X-Title": "stupid agent"]
        }
        if preset(of: account) == .openCodeGo {
            return [
                "x-opencode-session": "ses_" + conversation.uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                "User-Agent": "stupid-agent/\(appVersion)",
            ]
        }
        return nil
    }

    /// The app's version, for servers that want clients to name themselves.
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    public var model: Model {
        makeModel(id: modelId.trimmingCharacters(in: .whitespaces), reasoning: reasoning, input: acceptsImages ? [.text, .image] : [.text])
    }
}

/// A model id's short name for tight spaces: what follows the vendor prefix (`openai/gpt-4o-mini` → `gpt-4o-mini`).
public func shortModelName(_ id: String) -> String {
    id.split(separator: "/").last.map(String.init) ?? id
}

/// The App Group the app shares with its keyboard.
public let appGroupIdentifier = "group.net.stupidtech.StupidAgent"

/// Settings persisted in user defaults, keys and tokens in the Keychain. The keys, tokens and servers sync with iCloud
/// Keychain; the other settings, such as the chosen model, are each device's own.
public struct SettingsStore: Sendable {
    private static let settingsKey = "modelSettings"
    /// The legacy server's key. Its name predates accounts, so existing keys stay where they are; other servers' keys
    /// are `apiKey.<server id>`.
    private static let apiKeyAccount = "apiKey"
    private static let openRouterKeyAccount = "openRouterKey"
    private static let chatGPTTokensAccount = "chatGPTTokens"
    private static let openCodeTokensAccount = "openCodeTokens"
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
    /// The servers, one synced item each by id, so their keys have something to go with on another device. The list in
    /// the settings is this device's copy, brought up to date by `refreshServers`.
    private let servers: Keychain
    /// Whether this device's servers from before they synced were added to the synced ones.
    private static let serversSyncedKey = "serversSynced"

    public init(defaults: UserDefaults, keychain: Keychain, secretsInDefaults: Bool = SettingsStore.isSimulator, servers: Keychain? = nil) {
        self.defaults = defaults
        self.keychain = keychain
        self.secretsInDefaults = secretsInDefaults
        self.servers = servers ?? Keychain(
            service: "\(keychain.service).servers", accessGroup: keychain.accessGroup, inDefaults: secretsInDefaults ? defaults : nil)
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
    public func migrate(from legacyDefaults: UserDefaults = .standard, legacyKeychain: Keychain = Keychain(service: keychainService, synced: false)) throws {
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
        // Only what changed here: another device may have changed the others since.
        let before = load().servers
        for server in settings.servers where !before.contains(server) { try saveServer(server) }
        for server in before where !settings.servers.contains(where: { $0.id == server.id }) { try servers.delete(account: server.id) }
        try saveHere(settings)
    }

    private func saveHere(_ settings: ModelSettings) throws {
        defaults.set(try JSONEncoder().encode(settings), forKey: Self.settingsKey)
    }

    private func saveServer(_ server: ServerAccount) throws {
        try servers.write(String(decoding: try JSONEncoder().encode(server), as: UTF8.self), account: server.id)
    }

    // MARK: Syncing

    /// Moves the keys and tokens that earlier builds kept on this device only to the synced Keychain.
    public func syncSecrets() throws {
        guard !secretsInDefaults else { return }
        try keychain.adoptItemsOnThisDevice()
    }

    /// Brings the saved settings up to date with servers added, changed and removed on the user's other devices, and
    /// returns them. The first time, it adds this device's servers to the synced ones.
    public func refreshServers() throws -> ModelSettings {
        var settings = load()
        var synced = try servers.items().mapValues { try JSONDecoder().decode(ServerAccount.self, from: Data($0.utf8)) }
        if !defaults.bool(forKey: Self.serversSyncedKey) {
            for server in settings.servers where synced[server.id] == nil {
                try saveServer(server)
                synced[server.id] = server
            }
            defaults.set(true, forKey: Self.serversSyncedKey)
        }
        let before = settings
        for server in settings.servers where synced[server.id] == nil { settings.remove(account: server.account) }
        settings.servers = settings.servers.compactMap { synced[$0.id] }
        let known = Set(settings.servers.map(\.id))
        settings.servers += synced.values.filter { !known.contains($0.id) }.sorted { $0.id < $1.id }
        if settings != before { try saveHere(settings) }
        return settings
    }

    /// Whether this device was refused with this refresh token. Kept here rather than deleting the synced tokens:
    /// another device may have refreshed them, and its new ones arrive later.
    private func isRejected(_ refreshToken: String, account: String) -> Bool {
        defaults.string(forKey: "rejected.\(account)") == Self.digest(refreshToken)
    }

    private func reject(_ refreshToken: String, account: String) {
        defaults.set(Self.digest(refreshToken), forKey: "rejected.\(account)")
    }

    private static func digest(_ token: String) -> String {
        Data(SHA256.hash(data: Data(token.utf8))).base64EncodedString()
    }

    func rejectChatGPTTokens(_ tokens: ChatGPTTokens) { reject(tokens.refreshToken, account: Self.chatGPTTokensAccount) }
    func rejectOpenCodeTokens(_ tokens: OpenCodeTokens) { reject(tokens.refreshToken, account: Self.openCodeTokensAccount) }

    // MARK: Keys and tokens

    /// A server's pasted key.
    public func apiKey(server id: String) -> String? { secret(Self.keyAccount(server: id)) }

    public func setAPIKey(_ key: String?, server id: String) throws { try setSecret(key, account: Self.keyAccount(server: id)) }

    private static func keyAccount(server id: String) -> String {
        id == ModelAccount.legacyServerId ? apiKeyAccount : "\(apiKeyAccount).\(id)"
    }

    /// The key OpenRouter issued when the user signed in.
    public func openRouterKey() -> String? { secret(Self.openRouterKeyAccount) }

    public func setOpenRouterKey(_ key: String?) throws { try setSecret(key, account: Self.openRouterKeyAccount) }

    /// Nil also when this device was refused with the saved ones.
    public func chatGPTTokens() -> ChatGPTTokens? {
        guard let json = secret(Self.chatGPTTokensAccount) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let tokens = try? decoder.decode(ChatGPTTokens.self, from: Data(json.utf8)),
              !isRejected(tokens.refreshToken, account: Self.chatGPTTokensAccount) else { return nil }
        return tokens
    }

    public func setChatGPTTokens(_ tokens: ChatGPTTokens?) throws {
        guard let tokens else { return try setSecret(nil, account: Self.chatGPTTokensAccount) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try setSecret(String(decoding: try encoder.encode(tokens), as: UTF8.self), account: Self.chatGPTTokensAccount)
        // The issued client id outlives the tokens: later sign-ins use it rather than registering again.
        defaults.set(tokens.clientID, forKey: Self.chatGPTClientIDKey)
    }

    public func openCodeTokens() -> OpenCodeTokens? {
        guard let json = secret(Self.openCodeTokensAccount) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let tokens = try? decoder.decode(OpenCodeTokens.self, from: Data(json.utf8)),
              !isRejected(tokens.refreshToken, account: Self.openCodeTokensAccount) else { return nil }
        return tokens
    }

    public func setOpenCodeTokens(_ tokens: OpenCodeTokens?) throws {
        guard let tokens else { return try setSecret(nil, account: Self.openCodeTokensAccount) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try setSecret(String(decoding: try encoder.encode(tokens), as: UTF8.self), account: Self.openCodeTokensAccount)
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

    /// Whether the account can send requests: signed in, or for a server whether a key is saved.
    public func hasCredential(for account: ModelAccount) -> Bool {
        switch account {
        case .chatGPT: chatGPTTokens() != nil
        case .openRouter: !(openRouterKey() ?? "").isEmpty
        case .openCodeGo: openCodeTokens() != nil
        case let .server(id): !(apiKey(server: id) ?? "").isEmpty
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

    /// The bearer for `account`, or nil for a server without a key.
    public func bearer(for account: ModelAccount) async throws -> String? {
        switch account {
        case let .server(id):
            return store.apiKey(server: id)
        case .openRouter:
            guard let key = store.openRouterKey(), !key.isEmpty else { throw AssistantError("Sign in to OpenRouter in Settings.") }
            return key
        case .chatGPT:
            return try await chatGPTAccessToken()
        case .openCodeGo:
            return try await openCodeAccessToken()
        }
    }

    private var refreshingOpenCode: Task<OpenCodeTokens, Error>?

    private func openCodeAccessToken() async throws -> String {
        if let refreshingOpenCode { return try await refreshingOpenCode.value.accessToken }
        guard let tokens = store.openCodeTokens() else { throw AssistantError("Sign in to OpenCode Go in Settings.") }
        guard tokens.needsRefresh() else { return tokens.accessToken }
        let store = store
        let session = session
        let task = Task {
            do {
                let fresh = try await OpenCodeAuth.refresh(tokens, session: session)
                try store.setOpenCodeTokens(fresh)
                return fresh
            } catch let error as OAuthError where error.code.map(OpenCodeAuth.signInAgainCodes.contains) == true {
                // Another device may have refreshed them first, which ends the ones sent here.
                if let newer = store.openCodeTokens(), newer.refreshToken != tokens.refreshToken, !newer.needsRefresh() { return newer }
                store.rejectOpenCodeTokens(tokens)
                throw AssistantError("Your OpenCode sign-in ended. Sign in to OpenCode Go again in Settings.")
            }
        }
        refreshingOpenCode = task
        defer { refreshingOpenCode = nil }
        return try await task.value.accessToken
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
                // Another device may have refreshed them first, which ends the ones sent here.
                if let newer = store.chatGPTTokens(), newer.refreshToken != tokens.refreshToken, !newer.needsRefresh() { return newer }
                // The saved tokens are useless here, and using them again would hide that.
                store.rejectChatGPTTokens(tokens)
                throw AssistantError("Your ChatGPT session ended. Sign in with ChatGPT again in Settings.")
            }
        }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value.accessToken
    }
}

/// Wraps a stream function so each request carries the account's bearer, read when the request starts. On
/// ChatGPT it also drops the request fields Sign in with ChatGPT rejects (`temperature`, `max_output_tokens`).
public func authorizing(_ base: @escaping StreamFunction = defaultStreamFunction, credentials: Credentials, account: @escaping @Sendable () async -> ModelAccount) -> StreamFunction {
    { model, context, options in
        var options = options
        let account = await account()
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

