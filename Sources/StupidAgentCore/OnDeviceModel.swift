import Foundation
import PiAI

// The on-device model: which one, when it's used, and LFM3's chat format. The llama.cpp runtime that runs it is in
// StupidAgentLocalModel (iOS only); everything here is plain Swift so `swift test` covers it on macOS.

/// When conversations and the Action Button use the downloaded model instead of the account's.
public enum OnDeviceModelUse: String, Codable, Sendable, CaseIterable, Hashable {
    /// Never.
    case off
    /// When the device has no network connection.
    case whenOffline
    /// For every request, online or not.
    case always

    public var title: String {
        switch self {
        case .off: "Off"
        case .whenOffline: "When Offline"
        case .always: "Always"
        }
    }

    /// Whether a request goes to the on-device model. `always` does even when the model isn't downloaded, so the
    /// request fails saying so rather than quietly going online.
    public func usesOnDevice(isOnline: Bool, isDownloaded: Bool) -> Bool {
        switch self {
        case .off: false
        case .whenOffline: !isOnline && isDownloaded
        case .always: true
        }
    }
}

/// A model file the app downloads and runs with llama.cpp.
public struct OnDeviceModel: Sendable, Hashable {
    public let id: String
    public let name: String
    public let fileName: String
    public let url: URL
    public let byteCount: Int64
    /// Hex SHA-256 of the file; a download that doesn't match is discarded.
    public let sha256: String
    /// Tokens the runtime allocates: the app's agent prompt and tools take about 6k.
    public let contextWindow: Int

    /// LiquidAI's LFM3 1.7B at 4-bit (Q4_K_M), from LiquidAI's own repository. Chosen by benchmark (see
    /// docs/IMPLEMENTATION.md): the most accurate tool caller of the small models tried, and the fastest.
    public static let lfm3 = OnDeviceModel(
        id: "lfm3-1.7b-q4_k_m",
        name: "LFM3 1.7B",
        fileName: "LFM3-1.7B-Q4_K_M.gguf",
        url: URL(string: "https://huggingface.co/LiquidAI/LFM3-1.7B-GGUF/resolve/main/LFM3-1.7B-Q4_K_M.gguf")!,
        byteCount: 1_099_627_808,
        sha256: "3793e1e6e2266919d6e015287221b41100175a98eddaba92e111aed3b05c93c4",
        contextWindow: 16384
    )

    /// The model the app offers.
    public static let current = lfm3

    /// The id it has in the model picker and `ModelSettings.modelId` when chosen as the conversation model.
    public var modelId: String { "on-device/\(id)" }

    /// Whether a model id is an on-device model's.
    public static func isOnDevice(_ modelId: String) -> Bool {
        modelId.hasPrefix("on-device/")
    }

    /// The swift pi API name the on-device stream function answers to.
    public static let api = "lfm3-local"
    public static let provider = "on-device"

    /// The swift pi model for requests sent to it.
    public var model: Model {
        Model(id: id, name: name, api: Self.api, provider: Self.provider, baseURL: "", reasoning: true, input: [.text], contextWindow: contextWindow, maxTokens: 4096)
    }

    /// Application Support/Models, created if missing. Model files there are excluded from backups.
    public static func directory(fileManager: FileManager = .default) throws -> URL {
        let support = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = support.appendingPathComponent("Models", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    public func fileURL(in directory: URL) -> URL {
        directory.appendingPathComponent(fileName)
    }
}

/// A model id as people read it: the on-device model by name, others by the part after the provider.
public func modelDisplayName(_ id: String) -> String {
    id == OnDeviceModel.current.modelId ? "\(OnDeviceModel.current.name) (On Device)" : shortModelName(id)
}

/// Sends a request to `onDevice` (with the on-device model) when `useOnDevice` says so, else to `online` unchanged.
/// The decision is made per request, so a conversation switches as the connection comes and goes.
public func routing(
    online: @escaping StreamFunction,
    onDevice: @escaping StreamFunction,
    model onDeviceModel: OnDeviceModel = .current,
    useOnDevice: @escaping @Sendable () async -> Bool
) -> StreamFunction {
    { model, context, options in
        if await useOnDevice() {
            return await onDevice(onDeviceModel.model, context, options)
        }
        return await online(model, context, options)
    }
}

// MARK: - LFM3 chat format

/// LFM3's chat template, for llama.cpp's C API, which can't run the model's Jinja template. Matches the template in
/// the GGUF for text conversations with tools (checked against llama-server's rendering in the tests).
public enum LFM3Prompt {
    public static let bos = "<|startoftext|>"
    /// Stands in for an image, since LFM3 1.7B reads text only.
    public static let imageOmitted = "(An image was attached here. The on-device model reads text only, so it can't see it.)"

    /// The prompt as segments that are tokenized one by one and concatenated: the system turn (with the BOS token),
    /// one per message, then the generation prompt. Segment boundaries fall on turn boundaries, so a request that
    /// extends an earlier one shares its tokens exactly, which lets the runtime reuse what it already processed.
    public static func segments(context: TranscriptContext, thinking: Bool) -> [String] {
        let context = collapseSystemMessages(context)
        var system = ""
        var messages: [Message] = []
        for message in context.messages {
            if case let .system(message) = message {
                system = systemMessageText(message)
            } else {
                messages.append(message)
            }
        }
        let tools = getCurrentTools(context.messages)
        if !tools.isEmpty {
            system += (system.isEmpty ? "" : "\n\n") + "<tools>\n" + tools.map(toolLine).joined(separator: "\n") + "\n</tools>"
        }
        var segments = [bos + (system.isEmpty ? "" : "<|im_start|>system\n\(system)<|im_end|>\n")]

        let lastUser = messages.lastIndex { if case .user = $0 { true } else { false } } ?? -1
        for (index, message) in messages.enumerated() {
            switch message {
            case .system:
                break
            case let .user(user):
                let text = user.content.map { block -> String in
                    switch block {
                    case let .text(text): text.text
                    case .image: imageOmitted
                    }
                }.joined(separator: "\n")
                segments.append("<|im_start|>user\n\(text)<|im_end|>\n")
            case let .assistant(assistant):
                let text = assistant.content.compactMap { block -> String? in
                    if case let .text(text) = block { return text.text }
                    return nil
                }.joined()
                let calls = assistant.toolCalls
                // An aborted or failed response with nothing in it isn't replayed, as in the other providers.
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, calls.isEmpty { continue }
                // Thinking is kept only for the turn in progress (after the last user message), as the template does.
                let thinkingText = assistant.content.compactMap { block -> String? in
                    if case let .thinking(thinking) = block { return thinking.thinking }
                    return nil
                }.joined(separator: "\n")
                let think = index > lastUser && !thinkingText.isEmpty ? "<think>\(thinkingText)</think>" : "<think></think>"
                segments.append("<|im_start|>assistant\n\(think)\(text)\(calls.map(toolCall).joined(separator: "\n\n"))<|im_end|>\n")
            case let .toolResult(result):
                var text = contentText(result.content)
                if result.content.contains(where: { if case .image = $0 { true } else { false } }) {
                    text += (text.isEmpty ? "" : "\n") + imageOmitted
                }
                segments.append("<|im_start|>tool\n<tool_response>\n\(text)\n</tool_response><|im_end|>\n")
            }
        }
        segments.append("<|im_start|>assistant\n" + (thinking ? "<think>" : "<think></think>"))
        return segments
    }

    /// A tool as the template lists it: name, description, then parameters.
    static func toolLine(_ tool: Tool) -> String {
        "{\"name\": \(json(.string(tool.name))), \"description\": \(json(.string(tool.description))), \"parameters\": \(json(tool.parameters))}"
    }

    /// A tool call in LFM3's XML form.
    static func toolCall(_ call: ToolCall) -> String {
        var text = "<tool_call>\n<function=\(call.name)>\n"
        for key in call.arguments.keys.sorted() {
            text += "<parameter=\(key)>\n\(argument(call.arguments[key] ?? .null))\n</parameter>\n"
        }
        return text + "</function>\n</tool_call>"
    }

    /// An argument value: strings as they are, everything else as JSON.
    static func argument(_ value: JSONValue) -> String {
        if case let .string(text) = value { return text }
        return json(value)
    }

    /// JSON the way the template's `tojson` writes it: `", "` and `": "` separators, keys sorted (Swift dictionaries
    /// have no order, and a stable prompt keeps the runtime's cache valid), non-ASCII and `/` unescaped.
    public static func json(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case let .bool(flag): return flag ? "true" : "false"
        case let .number(number):
            if number.rounded() == number, abs(number) < 1e15 { return String(Int64(number)) }
            return String(number)
        case let .string(text): return quoted(text)
        case let .array(items): return "[" + items.map(json).joined(separator: ", ") + "]"
        case let .object(object):
            return "{" + object.keys.sorted().map { "\(quoted($0)): \(json(object[$0] ?? .null))" }.joined(separator: ", ") + "}"
        }
    }

    private static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case let scalar where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

// MARK: - LFM3 output

/// Turns LFM3's generated text into swift pi events as it arrives: thinking up to `</think>`, then text, with
/// `<tool_call>` blocks parsed into tool calls. Not thread-safe: feed it from one place.
public final class LFM3Response {
    public private(set) var output: AssistantMessage
    private let push: (AssistantMessageEvent) -> Void
    private let tools: [String: Tool]
    private enum Mode { case thinking, text, toolCall }
    private var mode: Mode
    /// Text not yet assigned: it may be the start of a tag.
    private var pending = ""
    /// Whitespace held back until something else follows, so the gap between tool calls doesn't become a text block.
    private var heldWhitespace = ""
    private var thinkingIndex: Int?
    private var textIndex: Int?
    private var callCount = 0

    /// `thinking` says whether the prompt ended inside `<think>`.
    public init(model: Model, tools: [Tool], thinking: Bool, push: @escaping (AssistantMessageEvent) -> Void) {
        output = AssistantMessage(api: model.api, provider: model.provider, model: model.id, stopReason: .pending)
        self.push = push
        self.tools = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        mode = thinking ? .thinking : .text
    }

    public func start() {
        push(.start(partial: output))
    }

    /// Adds generated text.
    public func feed(_ text: String) {
        pending += text
        while true {
            switch mode {
            case .thinking:
                if let close = pending.range(of: "</think>") {
                    appendThinking(String(pending[..<close.lowerBound]))
                    pending = String(pending[close.upperBound...])
                    mode = .text
                } else {
                    let keep = Self.partialTagLength(pending, "</think>")
                    appendThinking(String(pending.dropLast(keep)))
                    pending = String(pending.suffix(keep))
                    return
                }
            case .text:
                // With thinking off the model sometimes thinks anyway, closing a `</think>` the prompt already
                // closed (Liquid: "enable_thinking=False … can be inconsistent"). What it wrote before is thinking.
                if let close = pending.range(of: "</think>"),
                   pending.range(of: "<tool_call>").map({ close.lowerBound < $0.lowerBound }) ?? true {
                    appendText(String(pending[..<close.lowerBound]))
                    reclassifyTextAsThinking()
                    pending = String(pending[close.upperBound...])
                    continue
                }
                if let open = pending.range(of: "<tool_call>") {
                    appendText(String(pending[..<open.lowerBound]))
                    heldWhitespace = ""
                    pending = String(pending[open.upperBound...])
                    mode = .toolCall
                } else {
                    let keep = max(Self.partialTagLength(pending, "<tool_call>"), Self.partialTagLength(pending, "</think>"))
                    appendText(String(pending.dropLast(keep)))
                    pending = String(pending.suffix(keep))
                    return
                }
            case .toolCall:
                guard let close = pending.range(of: "</tool_call>") else { return }
                addToolCall(String(pending[..<close.lowerBound]))
                pending = String(pending[close.upperBound...])
                mode = .text
            }
        }
    }

    /// Ends the response: flushes what's left, closes the blocks and pushes `done`. `stopReason` is `stop` or
    /// `length`; it becomes `toolUse` when the response called tools.
    public func finish(stopReason: StopReason, usage: Usage) {
        switch mode {
        case .thinking:
            appendThinking(pending)
        case .text:
            appendText(pending)
        case .toolCall:
            // The model can end right after `</function>` without closing the call.
            addToolCall(pending)
        }
        pending = ""
        output.usage = usage
        output.stopReason = output.toolCalls.isEmpty ? stopReason : .toolUse
        for index in output.content.indices {
            switch output.content[index] {
            case let .text(block): push(.textEnd(contentIndex: index, content: block.text, partial: output))
            case let .thinking(block): push(.thinkingEnd(contentIndex: index, content: block.thinking, partial: output))
            case let .toolCall(call): push(.toolCallEnd(contentIndex: index, toolCall: call, partial: output))
            }
        }
        push(.done(reason: output.stopReason, message: output))
    }

    /// Ends the response as failed or aborted.
    public func fail(_ reason: StopReason, message: String, usage: Usage) {
        output.usage = usage
        output.stopReason = reason
        output.errorMessage = message
        push(.error(reason: reason, error: output))
    }

    private func appendThinking(_ text: String) {
        guard !text.isEmpty else { return }
        let index: Int
        if let thinkingIndex {
            index = thinkingIndex
        } else {
            index = output.content.count
            thinkingIndex = index
            output.content.append(.thinking(ThinkingContent(thinking: "")))
            push(.thinkingStart(contentIndex: index, partial: output))
        }
        if case var .thinking(block) = output.content[index] {
            block.thinking += text
            output.content[index] = .thinking(block)
        }
        push(.thinkingDelta(contentIndex: index, delta: text, partial: output))
    }

    /// Turns the text block so far into thinking, in place, so the final message has it as thinking. The deltas
    /// already sent stay sent; consumers that render the partial message (the agent's updates) see the change.
    private func reclassifyTextAsThinking() {
        heldWhitespace = ""
        guard let index = textIndex, case let .text(block) = output.content[index] else { return }
        if let thinkingIndex, case var .thinking(thinking) = output.content[thinkingIndex] {
            thinking.thinking += block.text
            output.content[thinkingIndex] = .thinking(thinking)
            output.content.remove(at: index)
        } else {
            output.content[index] = .thinking(ThinkingContent(thinking: block.text))
            thinkingIndex = index
        }
        textIndex = nil
    }

    private func appendText(_ text: String) {
        guard !text.isEmpty else { return }
        if text.allSatisfy(\.isWhitespace) {
            heldWhitespace += text
            return
        }
        // Text before anything else starts without the template's leading newline, if the model wrote one.
        var delta = heldWhitespace + text
        heldWhitespace = ""
        let index: Int
        if let textIndex {
            index = textIndex
        } else {
            delta = String(delta.drop { $0.isNewline })
            index = output.content.count
            textIndex = index
            output.content.append(.text(TextContent(text: "")))
            push(.textStart(contentIndex: index, partial: output))
        }
        if case var .text(block) = output.content[index] {
            block.text += delta
            output.content[index] = .text(block)
        }
        push(.textDelta(contentIndex: index, delta: delta, partial: output))
    }

    private func addToolCall(_ block: String) {
        callCount += 1
        var call = Self.parseToolCall(block, tools: tools)
        call.id = "call_\(callCount)_\(UUID().uuidString.prefix(8).lowercased())"
        let index = output.content.count
        output.content.append(.toolCall(call))
        push(.toolCallStart(contentIndex: index, partial: output))
        // Later text is a new block, after the call.
        textIndex = nil
    }

    /// A `<tool_call>` block's contents. Values are converted with the tool's schema: strings stay as written,
    /// other types are read as JSON. A block that can't be read becomes a call with `argumentsError`, which the
    /// agent reports back to the model.
    static func parseToolCall(_ block: String, tools: [String: Tool]) -> ToolCall {
        let ns = block as NSString
        guard let function = try? NSRegularExpression(pattern: #"<function=([^>\n]+)>"#),
              let match = function.firstMatch(in: block, range: NSRange(location: 0, length: ns.length)) else {
            return ToolCall(id: "", name: "", arguments: [:], argumentsError: "The tool call has no <function=name>: \(block.prefix(500))")
        }
        let name = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
        let properties = tools[name]?.parameters["properties"]?.objectValue ?? [:]
        var arguments: JSONObject = [:]
        if let parameter = try? NSRegularExpression(pattern: #"<parameter=([^>\n]+)>\n?(.*?)\n?</parameter>"#, options: [.dotMatchesLineSeparators]) {
            for found in parameter.matches(in: block, range: NSRange(location: 0, length: ns.length)) {
                let key = ns.substring(with: found.range(at: 1)).trimmingCharacters(in: .whitespaces)
                let raw = ns.substring(with: found.range(at: 2))
                arguments[key] = value(raw, schema: properties[key])
            }
        }
        return ToolCall(id: "", name: name, arguments: arguments)
    }

    static func value(_ raw: String, schema: JSONValue?) -> JSONValue {
        let types: [String] = switch schema?["type"] {
        case let .string(type)?: [type]
        case let .array(types)?: types.compactMap(\.stringValue)
        default: []
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // A string (or nullable string) parameter keeps what was written, even "120" or "true".
        if !types.isEmpty, types.allSatisfy({ $0 == "string" || $0 == "null" }) {
            return types.contains("null") && trimmed == "null" ? .null : .string(raw)
        }
        if !trimmed.isEmpty, let parsed = try? JSONValue.parse(trimmed) {
            return parsed
        }
        return .string(raw)
    }

    /// How many trailing characters of `text` could be the start of `tag`.
    static func partialTagLength(_ text: String, _ tag: String) -> Int {
        let limit = min(text.count, tag.count - 1)
        guard limit > 0 else { return 0 }
        for length in stride(from: limit, through: 1, by: -1) where tag.hasPrefix(text.suffix(length)) {
            return length
        }
        return 0
    }
}

/// Collects token bytes and hands back the text they complete: a token can end inside a multi-byte character.
public struct UTF8Collector: Sendable {
    private var bytes: [UInt8] = []

    public init() {}

    /// Adds bytes and returns the text that's now complete; an incomplete character at the end waits for the next.
    public mutating func append(_ more: [UInt8]) -> String {
        bytes += more
        for keep in 0 ... min(3, bytes.count) {
            let end = bytes.count - keep
            if let text = String(validating: bytes[0 ..< end], as: UTF8.self) {
                bytes.removeFirst(end)
                return text
            }
        }
        // Not valid however it's cut: decode with replacement rather than stall.
        let text = String(decoding: bytes, as: UTF8.self)
        bytes = []
        return text
    }

    /// What's left, with replacement characters for an incomplete character.
    public mutating func flush() -> String {
        defer { bytes = [] }
        return String(decoding: bytes, as: UTF8.self)
    }
}
