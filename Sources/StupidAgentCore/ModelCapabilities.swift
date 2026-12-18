import Foundation
import PiAI

// MARK: - Model lists

/// A model an account lists, with what the listing says it supports; nil where the listing doesn't say.
public struct ListedModel: Hashable, Sendable {
    public var id: String
    public var reasoning: Bool?
    public var acceptsImages: Bool?
    public var contextWindow: Int?

    public init(id: String, reasoning: Bool? = nil, acceptsImages: Bool? = nil, contextWindow: Int? = nil) {
        self.id = id
        self.reasoning = reasoning
        self.acceptsImages = acceptsImages
        self.contextWindow = contextWindow
    }

    /// What it supports from the listing where it says, else from the catalog, else nothing: a model nobody describes
    /// gets neither thinking nor images.
    public func choice(on account: ModelAccount, catalog: ModelCatalogEntry?) -> ModelChoice {
        ModelChoice(
            account: account, modelId: id,
            reasoning: reasoning ?? catalog?.reasoning ?? false,
            acceptsImages: acceptsImages ?? catalog?.acceptsImages ?? false,
            contextWindow: contextWindow ?? catalog?.contextWindow
        )
    }

    /// Reads one item of a model list. OpenRouter says `architecture.input_modalities` and `supported_parameters`;
    /// Anthropic `capabilities.image_input` and `capabilities.thinking`; ChatGPT's (Codex) list
    /// `supported_reasoning_levels` and `input_modalities`; OpenCode Go `capabilities.reasoning` and `modalities.input`.
    /// The context window is `context_length` (OpenRouter), `context_window` (Groq, ChatGPT), `max_input_tokens`
    /// (Anthropic) or `limit.context` (OpenCode Go).
    init?(item: JSONValue, slugs: Bool) {
        guard let id = slugs ? item["slug"]?.stringValue ?? item["id"]?.stringValue : item["id"]?.stringValue else { return nil }
        self.id = id
        if let parameters = item["supported_parameters"]?.arrayValue {
            reasoning = parameters.contains { $0.stringValue == "reasoning" }
        } else if let thinking = item["capabilities"]?["thinking"]?["supported"]?.boolValue {
            reasoning = thinking
        } else if let levels = item["supported_reasoning_levels"]?.arrayValue {
            reasoning = !levels.isEmpty
        } else if let supported = item["capabilities"]?["reasoning"]?["supported"]?.boolValue {
            reasoning = supported
        }
        if let modalities = item["architecture"]?["input_modalities"]?.arrayValue ?? item["input_modalities"]?.arrayValue {
            acceptsImages = modalities.contains { $0.stringValue == "image" }
        } else if let images = item["capabilities"]?["image_input"]?["supported"]?.boolValue {
            acceptsImages = images
        } else if let input = item["modalities"]?["input"]?.arrayValue {
            acceptsImages = input.contains { $0.stringValue?.hasPrefix("image") == true }
        }
        contextWindow = ["context_length", "context_window", "max_input_tokens"].lazy
            .compactMap { item[$0]?.intValue }.first { $0 > 0 } ?? item["limit"]?["context"]?.intValue.flatMap { $0 > 0 ? $0 : nil }
    }
}

/// The models an account offers. ChatGPT lists the models on the user's plan (`visibility == "list"`, by `slug`);
/// other servers list `GET {baseURL}/models`. OpenCode Go also lists embedding and decision models, and free models
/// only OpenCode itself may use (no Go allowance); neither can run a chat here.
public func fetchModels(settings: ModelSettings, account: ModelAccount, bearer: String?, session: URLSession = .shared) async throws -> [ListedModel] {
    let headers = settings.server(for: account)?.preset.modelListHeaders(apiKey: bearer)
    if case .server = account, settings.server(for: account) == nil { throw AssistantError("The server was removed.") }
    let json = try await fetchModelList(baseURL: settings.baseURL(for: account), apiKey: headers == nil ? bearer : nil, headers: headers, session: session)
    let items = json["data"]?.arrayValue ?? json["models"]?.arrayValue ?? []
    let chatGPT = account == .chatGPT
    let openCodeGo = settings.preset(of: account) == .openCodeGo
    let models = items.compactMap { item -> ListedModel? in
        if chatGPT, let visibility = item["visibility"]?.stringValue, visibility != "list" { return nil }
        if openCodeGo {
            if let type = item["type"]?.stringValue, type != "chat" { return nil }
            if case .null? = item["go"]?["monthly_usage"] { return nil }
        }
        return ListedModel(item: item, slugs: chatGPT)
    }
    return models.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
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

// MARK: - The models.dev catalog

/// What models.dev says a model supports.
public struct ModelCatalogEntry: Hashable, Sendable, Codable {
    public var reasoning: Bool
    public var acceptsImages: Bool
    /// `limit.context`; nil in a catalog saved before it was kept.
    public var contextWindow: Int?

    public init(reasoning: Bool, acceptsImages: Bool, contextWindow: Int? = nil) {
        self.reasoning = reasoning
        self.acceptsImages = acceptsImages
        self.contextWindow = contextWindow
    }
}

/// models.dev's catalog (opencode's source of model abilities), for servers whose model lists don't say what a model
/// supports: OpenAI, ChatGPT, Groq, DeepSeek and most others. Cut to what the app needs: per provider, each model's
/// reasoning and whether it takes images.
public struct ModelCatalog: Sendable, Codable {
    public static let url = URL(string: "https://models.dev/api.json")!

    /// Provider key → model id → abilities.
    public var providers: [String: [String: ModelCatalogEntry]]

    public init(providers: [String: [String: ModelCatalogEntry]]) {
        self.providers = providers
    }

    /// Reads models.dev's `api.json`.
    public init(modelsDevJSON data: Data) throws {
        struct Provider: Decodable {
            struct Model: Decodable {
                struct Modalities: Decodable { var input: [String]? }
                struct Limit: Decodable { var context: Int? }
                var limit: Limit?
                var reasoning: Bool?
                var attachment: Bool?
                var modalities: Modalities?
            }

            var models: [String: Model]
        }
        let decoded = try JSONDecoder().decode([String: Provider].self, from: data)
        providers = decoded.mapValues { provider in
            provider.models.mapValues { model in
                ModelCatalogEntry(
                    reasoning: model.reasoning ?? false, acceptsImages: model.modalities?.input?.contains("image") ?? false,
                    contextWindow: model.limit?.context.flatMap { $0 > 0 ? $0 : nil })
            }
        }
    }

    /// The provider's entry for the model, else any provider's for the same id, else for its short name
    /// (`openai/gpt-5` → `gpt-5`), so a custom server serving a known model still gets its abilities.
    public func entry(provider: String?, modelId: String) -> ModelCatalogEntry? {
        if let provider, let entry = providers[provider]?[modelId] { return entry }
        let short = shortModelName(modelId)
        for id in [modelId, short] {
            // Sorted, so the same id always finds the same provider's entry.
            for key in providers.keys.sorted() {
                if let entry = providers[key]?[id] { return entry }
            }
        }
        return nil
    }

    /// models.dev's provider key for an account's models.
    public static func provider(for account: ModelAccount, settings: ModelSettings) -> String? {
        switch account {
        case .chatGPT: return "openai"
        case .openRouter: return "openrouter"
        case .openCodeGo: return "opencode-go"
        case .server:
            switch settings.server(for: account)?.preset {
            case .openAI: return "openai"
            case .anthropic: return "anthropic"
            case .openRouter: return "openrouter"
            case .groq: return "groq"
            case .deepSeek: return "deepseek"
            case .openCodeGo: return "opencode-go"
            case .ollama, .lmStudio, .custom, nil: return nil
            }
        }
    }
}

/// Fetches models.dev's catalog once a day and keeps it in a file, so abilities are known offline and the 7 MB
/// download isn't repeated each launch.
public actor ModelCatalogStore {
    private let file: URL
    private let session: URLSession
    private let maxAge: TimeInterval
    private var loaded: (catalog: ModelCatalog, fetched: Date)?
    private var fetching: Task<ModelCatalog, Error>?

    public init(file: URL, session: URLSession = .shared, maxAge: TimeInterval = 24 * 60 * 60) {
        self.file = file
        self.session = session
        self.maxAge = maxAge
    }

    /// The catalog app's default file, in Caches.
    public static func appDefault() -> ModelCatalogStore {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return ModelCatalogStore(file: caches.appendingPathComponent("model-catalog.json"))
    }

    /// The catalog, fetched again when the saved copy is older than a day. A failed fetch with a saved copy uses the
    /// copy; without one it throws.
    public func catalog() async throws -> ModelCatalog {
        if loaded == nil, let data = try? Data(contentsOf: file), let catalog = try? JSONDecoder().decode(ModelCatalog.self, from: data) {
            let fetched = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            loaded = (catalog, fetched)
        }
        if let loaded, Date().timeIntervalSince(loaded.fetched) < maxAge { return loaded.catalog }
        do {
            return try await fetch()
        } catch {
            if let loaded { return loaded.catalog }
            throw error
        }
    }

    private func fetch() async throws -> ModelCatalog {
        if let fetching { return try await fetching.value }
        let session = session
        let task = Task {
            var request = URLRequest(url: ModelCatalog.url)
            request.timeoutInterval = 30
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
                throw AssistantError("models.dev answered \(http.statusCode).")
            }
            return try ModelCatalog(modelsDevJSON: data)
        }
        fetching = task
        defer { fetching = nil }
        let catalog = try await task.value
        try JSONEncoder().encode(catalog).write(to: file, options: .atomic)
        loaded = (catalog, Date())
        return catalog
    }
}
