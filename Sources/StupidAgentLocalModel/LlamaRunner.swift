// llama.cpp is iOS-only here (the XCFramework has device and simulator slices only); on macOS, where `swift test`
// builds the package, this target compiles empty.
#if canImport(llama)
import Foundation
import llama
import PiAI
import StupidAgentCore
import Synchronization

/// Runs the on-device model with llama.cpp: one request at a time, on its own queue.
///
/// After each request it keeps two snapshots of the sequence state: after the system turn (the prompt and tools,
/// the same for every request of a kind) and after the last request's messages. A request that starts with one of
/// them restores it and only processes the rest. LFM3 is a hybrid model whose recurrent state can't be rolled back
/// token by token, so snapshots, not cache trimming, are how a prefix is reused.
public final class LlamaRunner: @unchecked Sendable {
    public static let shared = LlamaRunner()

    public struct Settings: Sendable, Equatable {
        public var path: String
        /// Metal. iOS doesn't let a background app use the GPU, so requests run while the app isn't active use the CPU.
        public var gpu: Bool
        public var contextWindow: Int

        public init(path: String, gpu: Bool, contextWindow: Int) {
            self.path = path
            self.gpu = gpu
            self.contextWindow = contextWindow
        }
    }

    public struct Outcome: Sendable {
        public var promptTokens: Int
        /// Prompt tokens restored from a snapshot instead of processed.
        public var reusedTokens: Int
        public var outputTokens: Int
        /// `stop` at the end-of-turn token, `length` at the token limit.
        public var stopReason: StopReason
    }

    public struct Failure: Error, LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }
    }

    private struct Snapshot {
        var tokens: [llama_token]
        var state: [UInt8]
    }

    private let queue = DispatchQueue(label: "net.stupidtech.StupidAgent.llama", qos: .userInitiated)
    /// Set by `cancel()`; read by the generation loop and llama.cpp's abort callback.
    fileprivate let cancelled = Atomic<Bool>(false)

    // Touched only on `queue`.
    private var loaded: Settings?
    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var batch: OpaquePointer?
    private var systemSnapshot: Snapshot?
    private var lastSnapshot: Snapshot?
    /// Whether llama.cpp's backends are set up. Done on the first load, not in `init`: setting up Metal compiles its
    /// shader library, which took over 9 seconds on an iPhone, and `shared` is touched on the main thread.
    private var backendReady = false
    private static let batchSize = 512

    private init() {}

    /// Stops the request in progress: prompt processing at the next step, generation at the next token.
    public func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }

    /// Frees the model and its memory, e.g. before the file is deleted.
    public func unload() {
        queue.sync { self.free() }
    }

    /// Runs one request: processes the prompt `segments` (the first is the system turn) and generates until the
    /// end-of-turn token or `maxTokens`, handing each piece of text to `onText` as it completes. Blocks; call it off
    /// the main thread.
    public func generate(
        settings: Settings,
        segments: [String],
        maxTokens: Int,
        temperature: Float,
        onText: (String) -> Void
    ) throws -> Outcome {
        try queue.sync {
            try run(settings: settings, segments: segments, maxTokens: maxTokens, temperature: temperature, onText: onText)
        }
    }

    /// Loads the model and processes a system turn ahead of a request, such as while the user is still speaking, so
    /// the request restores it instead. A request waits for it (one queue). `segments` are a prompt's segments
    /// (`LFM3Prompt.segments`); only the first, the system turn, is processed. `done` gets how long it took, or the
    /// error.
    public func prewarm(settings: Settings, segments: [String], done: @escaping @Sendable (Result<TimeInterval, Error>) -> Void) {
        guard let system = segments.first else { return }
        queue.async { [self] in
            let started = Date()
            do {
                // The system turn and an empty generation prompt; nothing is generated.
                _ = try run(settings: settings, segments: [system, ""], maxTokens: 0, temperature: 0.1) { _ in }
                done(.success(Date().timeIntervalSince(started)))
            } catch {
                done(.failure(error))
            }
        }
    }

    /// One request, on the queue.
    private func run(
        settings: Settings,
        segments: [String],
        maxTokens: Int,
        temperature: Float,
        onText: (String) -> Void
    ) throws -> Outcome {
        do {
            cancelled.store(false, ordering: .relaxed)
            try load(settings)
            guard let context, let model, let batch, let vocab = llama_model_get_vocab(model) else {
                throw Failure(message: "The on-device model isn't loaded.")
            }

            // Tokenized per segment so boundaries match between requests (see LFM3Prompt.segments).
            let pieces = try segments.map { try tokenize($0, vocab: vocab) }
            let prompt = pieces.flatMap { $0 }
            let systemEnd = pieces.first?.count ?? 0
            let messagesEnd = prompt.count - (pieces.last?.count ?? 0)
            let room = Int(llama_n_ctx(context))
            guard prompt.count + 64 <= room else {
                throw Failure(message: "This conversation is too long for the on-device model: \(prompt.count) tokens of the \(room) it holds. Start a new conversation.")
            }

            // A prewarm of a system turn already processed has nothing to do.
            if maxTokens == 0, systemSnapshot?.tokens == prompt {
                return Outcome(promptTokens: prompt.count, reusedTokens: prompt.count, outputTokens: 0, stopReason: .stop)
            }

            // Restore the longest snapshot the prompt starts with (strictly shorter: the last token must be
            // processed again for its logits), else start empty.
            let memory = llama_get_memory(context)
            var position = 0
            for snapshot in [lastSnapshot, systemSnapshot].compactMap({ $0 }).sorted(by: { $0.tokens.count > $1.tokens.count })
                where snapshot.tokens.count < prompt.count && prompt.starts(with: snapshot.tokens) {
                llama_memory_clear(memory, true)
                let restored = snapshot.state.withUnsafeBufferPointer { buffer in
                    llama_state_seq_set_data(context, buffer.baseAddress, buffer.count, 0)
                }
                if restored > 0 {
                    position = snapshot.tokens.count
                    break
                }
            }
            if position == 0 { llama_memory_clear(memory, true) }
            let reused = position

            // The prompt, in batches, pausing at the system turn's end and before the generation prompt to snapshot.
            for stop in [systemEnd, messagesEnd, prompt.count] where stop > position {
                while position < stop {
                    let end = min(stop, position + Self.batchSize)
                    try process(Array(prompt[position ..< end]), from: position, logitsForLast: end == prompt.count, batch: batch, context: context)
                    position = end
                }
                if stop == systemEnd, systemSnapshot?.tokens != Array(prompt[..<systemEnd]) {
                    systemSnapshot = snapshot(tokens: Array(prompt[..<systemEnd]), context: context)
                } else if stop == messagesEnd, stop > systemEnd {
                    lastSnapshot = snapshot(tokens: Array(prompt[..<messagesEnd]), context: context)
                }
            }

            // Liquid's recommended sampling for tool use: temperature 0.1, top-k 50, repetition penalty 1.1.
            guard let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
                throw Failure(message: "Couldn't create a sampler.")
            }
            defer { llama_sampler_free(sampler) }
            llama_sampler_chain_add(sampler, llama_sampler_init_penalties(llama_vocab_n_tokens(vocab), 64, 1.1, 0, 0))
            llama_sampler_chain_add(sampler, llama_sampler_init_top_k(50))
            llama_sampler_chain_add(sampler, llama_sampler_init_temp(temperature))
            llama_sampler_chain_add(sampler, llama_sampler_init_dist(UInt32.random(in: 0 ... UInt32.max)))

            var collector = UTF8Collector()
            var generated = 0
            var stopReason = StopReason.length
            var piece = [CChar](repeating: 0, count: 256)
            while generated < maxTokens {
                if cancelled.load(ordering: .relaxed) { throw CancellationError() }
                let token = llama_sampler_sample(sampler, context, -1)
                if llama_vocab_is_eog(vocab, token) {
                    stopReason = .stop
                    break
                }
                generated += 1
                let count = llama_token_to_piece(vocab, token, &piece, Int32(piece.count), 0, true)
                if count > 0 {
                    let text = collector.append(piece[0 ..< Int(count)].map { UInt8(bitPattern: $0) })
                    if !text.isEmpty { onText(text) }
                }
                guard position < room else { break }
                try process([token], from: position, logitsForLast: true, batch: batch, context: context)
                position += 1
            }
            let rest = collector.flush()
            if !rest.isEmpty { onText(rest) }
            return Outcome(promptTokens: prompt.count, reusedTokens: reused, outputTokens: generated, stopReason: stopReason)
        }
    }

    // MARK: On the queue

    private func load(_ settings: Settings) throws {
        if loaded == settings, context != nil { return }
        free()
        if !backendReady {
            llama_backend_init()
            backendReady = true
        }
        guard FileManager.default.fileExists(atPath: settings.path) else {
            throw Failure(message: "The on-device model isn't downloaded. Download it in Settings → On-Device Model.")
        }
        var modelParams = llama_model_default_params()
        modelParams.n_gpu_layers = settings.gpu ? 999 : 0
        // CPU only means no Metal at all: with no layers offloaded llama.cpp still puts the KV cache and some ops on
        // the GPU, and iOS fails a background app's GPU work (llama_process returned -3 from the Action Button).
        var cpuOnly: [ggml_backend_dev_t?] = [ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU), nil]
        let loadedModel = cpuOnly.withUnsafeMutableBufferPointer { devices in
            if !settings.gpu { modelParams.devices = devices.baseAddress }
            return llama_model_load_from_file(settings.path, modelParams)
        }
        guard let model = loadedModel else {
            throw Failure(message: "Couldn't load the on-device model. Delete it in Settings and download it again.")
        }
        var contextParams = llama_context_default_params()
        contextParams.n_ctx = UInt32(settings.contextWindow)
        contextParams.n_batch = UInt32(Self.batchSize)
        contextParams.n_ubatch = UInt32(Self.batchSize)
        contextParams.n_seq_max = 1
        // Performance cores: the efficiency cores slow a CPU run down rather than speed it up.
        let threads = Int32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount - 2)))
        contextParams.n_threads = threads
        contextParams.n_threads_batch = threads
        contextParams.no_perf = true
        contextParams.offload_kqv = settings.gpu
        contextParams.op_offload = settings.gpu
        guard let context = llama_init_from_model(model, contextParams) else {
            llama_model_free(model)
            throw Failure(message: "Couldn't start the on-device model: not enough memory for its context.")
        }
        llama_set_abort_callback(context, { data in
            guard let data else { return false }
            return Unmanaged<LlamaRunner>.fromOpaque(data).takeUnretainedValue().cancelled.load(ordering: .relaxed)
        }, Unmanaged.passUnretained(self).toOpaque())
        guard let batch = llama_batch_ext_init(context) else {
            llama_free(context)
            llama_model_free(model)
            throw Failure(message: "Couldn't start the on-device model.")
        }
        self.model = model
        self.context = context
        self.batch = batch
        loaded = settings
    }

    private func free() {
        if let batch { llama_batch_ext_free(batch) }
        if let context { llama_free(context) }
        if let model { llama_model_free(model) }
        batch = nil
        context = nil
        model = nil
        loaded = nil
        systemSnapshot = nil
        lastSnapshot = nil
    }

    private func tokenize(_ text: String, vocab: OpaquePointer) throws -> [llama_token] {
        let utf8 = Array(text.utf8CString.dropLast())
        // At most one token per byte, plus one.
        var tokens = [llama_token](repeating: 0, count: utf8.count + 1)
        let count = utf8.withUnsafeBufferPointer { bytes in
            llama_tokenize(vocab, bytes.baseAddress, Int32(bytes.count), &tokens, Int32(tokens.count), false, true)
        }
        guard count >= 0 else { throw Failure(message: "Couldn't tokenize the prompt.") }
        return Array(tokens.prefix(Int(count)))
    }

    private func process(_ tokens: [llama_token], from start: Int, logitsForLast: Bool, batch: OpaquePointer, context: OpaquePointer) throws {
        llama_batch_ext_clear(batch)
        for (offset, token) in tokens.enumerated() {
            let index = llama_batch_ext_add_token(batch, 0, token)
            guard index >= 0 else { throw Failure(message: "Couldn't add a token to the batch (\(index)).") }
            var position = llama_pos(start + offset)
            llama_batch_ext_set_pos(batch, index, &position)
            if logitsForLast, offset == tokens.count - 1 {
                llama_batch_ext_set_output_logits(batch, index, true)
            }
        }
        let result = llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch)
        if result == 2 || cancelled.load(ordering: .relaxed) {
            // An abort leaves part of the batch in memory: the snapshots are still valid, the memory isn't.
            llama_memory_clear(llama_get_memory(context), true)
            throw CancellationError()
        }
        if result != 0 {
            llama_memory_clear(llama_get_memory(context), true)
            throw Failure(message: "The on-device model failed while processing (\(result)).")
        }
    }

    private func snapshot(tokens: [llama_token], context: OpaquePointer) -> Snapshot? {
        let size = llama_state_seq_get_size(context, 0)
        guard size > 0 else { return nil }
        var state = [UInt8](repeating: 0, count: size)
        let written = state.withUnsafeMutableBufferPointer { buffer in
            llama_state_seq_get_data(context, buffer.baseAddress, size, 0)
        }
        guard written > 0 else { return nil }
        if written < size { state.removeLast(size - written) }
        // About 12 KB a token for LFM3 1.7B: 90 MB for a 7k-token agent prompt.
        return Snapshot(tokens: tokens, state: state)
    }
}

/// A swift pi stream function for the on-device model. `settings` is read per request (the GPU can't be used in the
/// background). Each request ends `aborted` after `LlamaRunner.cancel()`.
public func onDeviceStreamFunction(runner: LlamaRunner = .shared, settings: @escaping @Sendable () async -> LlamaRunner.Settings) -> StreamFunction {
    { model, context, options in
        let stream = AssistantMessageEventStream()
        let runnerSettings = await settings()
        let thinking = options.reasoning != nil
        let segments = LFM3Prompt.segments(context: context, thinking: thinking)
        let tools = getCurrentTools(context.messages)
        let maxTokens = options.maxTokens ?? model.maxTokens
        let temperature = Float(options.temperature ?? 0.1)
        Thread.detachNewThread {
            let response = LFM3Response(model: model, tools: tools, thinking: thinking) { stream.push($0) }
            response.start()
            do {
                let outcome = try runner.generate(settings: runnerSettings, segments: segments, maxTokens: maxTokens, temperature: temperature) { text in
                    response.feed(text)
                }
                let usage = Usage(
                    input: outcome.promptTokens - outcome.reusedTokens, output: outcome.outputTokens, cacheRead: outcome.reusedTokens,
                    totalTokens: outcome.promptTokens + outcome.outputTokens
                )
                response.finish(stopReason: outcome.stopReason, usage: usage)
            } catch is CancellationError {
                response.fail(.aborted, message: "Request was aborted", usage: .zero)
            } catch {
                response.fail(.error, message: error.localizedDescription, usage: .zero)
            }
            stream.end()
        }
        return stream
    }
}
#endif
