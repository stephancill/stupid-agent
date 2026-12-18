// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import ActivityKit
import AppIntents
import AVFoundation
import PiAI
import Speech
import Synchronization
import StupidAgentActivity
import StupidAgentCore
import StupidAgentLocalModel
import SwiftUI

/// Ask by voice from the Action Button, Control Center or Shortcuts without opening the app. The widget extension's
/// control runs this intent; as a `LiveActivityIntent` it runs here, in the app's process. It starts the Live
/// Activity first (an `AudioRecordingIntent` must, or the recording is stopped), then listens. Pressing again stops.
///
/// Every step goes to `VoiceAskLog` so a device run shows where a background start fails.
struct VoiceAskIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Ask stupid agent"
    static let description = IntentDescription("Listens for a request, runs it with the assistant and shows the reply in a Live Activity.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try await VoiceAskRecorder.shared.toggle()
        return .result()
    }
}

struct VoiceAskShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: VoiceAskIntent(),
            phrases: ["Ask \(.applicationName)"],
            shortTitle: "Ask by Voice",
            systemImageName: "waveform"
        )
    }
}

enum VoiceAskError: Error, CustomLocalizedStringResourceConvertible {
    case notAllowed
    case recognizerUnavailable
    case couldNotListen(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case let .couldNotListen(reason): "Couldn't listen: \(reason)"
        case .notAllowed: Features.keyboard
            ? "Allow the microphone and speech recognition in stupid agent → Settings → Keyboard."
            : "Allow the microphone and speech recognition in stupid agent → Settings → Action Button → Permissions."
        case .recognizerUnavailable: "Speech recognition is unavailable right now."
        }
    }
}

/// Listens with `AVAudioEngine` and `SFSpeechRecognizer`, stops after a pause as the keyboard does, then runs the
/// keyboard's assistant on what it heard and shows the reply in the Live Activity.
@MainActor
final class VoiceAskRecorder {
    static let shared = VoiceAskRecorder()

    private static let silence: TimeInterval = 1.4
    private static let longestRequest: TimeInterval = 30
    /// How long the reply stays in the Dynamic Island before the activity ends; it stays on the Lock Screen longer.
    private static let replyShown: Duration = .seconds(8)

    /// Starting it right after the session is activated in the background can fail with Core Audio 'what'
    /// (2003329396), and retrying the same engine in the same session never helped, so `startEngine` reactivates the
    /// session and builds a new engine before each retry.
    private var engine = AVAudioEngine()
    private var isEngineRunning = false
    /// The Live Activity is kept by id: `Activity` isn't Sendable, so it's looked up where it's used.
    private var activityID: String?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var transcript = ""
    private var listenStarted = Date()
    private var lastTranscriptChange = Date()
    private var isListening = false
    private var isFinishing = false
    private var isWorking = false
    /// Ends the shown reply's activity after `replyShown`; cancelled by a new request.
    private var pendingEnd: Task<Void, Never>?
    private var replyBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Set when an on-device request was stopped because background time was running out.
    private var outOfBackgroundTime = false
    /// The time the on-device model's system turn was prepared for, which the request then uses as now.
    private var preparedAt: Date?
    /// Seconds of background time left at which an on-device request is stopped, so the reply can still be shown.
    private static let backgroundReserve: TimeInterval = 6

    func toggle() async throws {
        if !isListening, !isFinishing, !isWorking { VoiceAskLog.origin = .now }
        // The route is decided when the request is sent, seconds from now: the connection must be known by then.
        Connectivity.start()
        VoiceAskLog.append("intent: app state \(Self.describe(UIApplication.shared.applicationState)), protected data \(UIApplication.shared.isProtectedDataAvailable ? "available (unlocked)" : "unavailable (locked)"), listening \(isListening), working \(isWorking)")
        if isListening {
            VoiceAskLog.append("second press: stopping")
            return stop()
        }
        guard !isFinishing, !isWorking else {
            VoiceAskLog.append("still answering the last request: ignored")
            return
        }
        do {
            try await start()
        } catch {
            VoiceAskLog.append("start failed: \(Self.describe(error))")
            await fail(error)
            throw (error as? VoiceAskError) ?? .couldNotListen(Self.describe(error))
        }
    }

    private func start() async throws {
        guard AVAudioApplication.shared.recordPermission == .granted, SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw VoiceAskError.notAllowed
        }
        guard let recognizer = SFSpeechRecognizer() ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")), recognizer.isAvailable else {
            throw VoiceAskError.recognizerUnavailable
        }

        pendingEnd?.cancel()
        pendingEnd = nil
        endReplyBackgroundTask()
        await Self.endAllActivities()
        VoiceAskLog.append("live activities enabled: \(ActivityAuthorizationInfo().areActivitiesEnabled)")
        activityID = try Activity.request(
            attributes: VoiceAskAttributes(),
            content: ActivityContent(state: .init(phase: .listening, text: ""), staleDate: nil)
        ).id
        VoiceAskLog.append("live activity started")

        try activateSession()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .search
        self.request = request

        try await startEngine(feeding: request)

        transcript = ""
        listenStarted = Date()
        lastTranscriptChange = Date()
        isListening = true
        isFinishing = false
        prepareOnDeviceModel()
        // @Sendable: the recognizer calls back on its own queue, so the closure mustn't inherit the main actor.
        recognition = recognizer.recognitionTask(with: request) { @Sendable result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failure = error.map { Self.describe($0) }
            Task { @MainActor in VoiceAskRecorder.shared.recognized(text: text, isFinal: isFinal, error: failure) }
        }
        Task { await watchForSilence() }
    }

    private func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        let inputs = session.currentRoute.inputs.map(\.portType.rawValue).joined(separator: ", ")
        VoiceAskLog.append("audio session active: input available \(session.isInputAvailable), inputs [\(inputs)], \(Int(session.sampleRate)) Hz")
    }

    /// Up to three attempts; before each retry the session is deactivated and activated again and the engine is new.
    private func startEngine(feeding request: SFSpeechAudioBufferRecognitionRequest) async throws {
        endAudio()
        let waits: [Duration] = [.zero, .milliseconds(300), .milliseconds(1000)]
        for (attempt, wait) in waits.enumerated() {
            if attempt > 0 {
                try? AVAudioSession.sharedInstance().setActive(false)
                try await Task.sleep(for: wait)
                try activateSession()
                engine = AVAudioEngine()
            }
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                VoiceAskLog.append("attempt \(attempt + 1): no input format yet")
                if attempt == waits.count - 1 { throw AssistantError("The microphone has no input format.") }
                continue
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tap(into: request))
            engine.prepare()
            do {
                try engine.start()
                isEngineRunning = true
                VoiceAskLog.append("engine started on attempt \(attempt + 1): \(Int(format.sampleRate)) Hz, \(format.channelCount) ch")
                return
            } catch {
                input.removeTap(onBus: 0)
                engine.reset()
                VoiceAskLog.append("attempt \(attempt + 1) failed: \(Self.describe(error))")
                if attempt == waits.count - 1 { throw error }
            }
        }
    }

    /// Built outside the main actor: the engine calls the tap on its audio thread.
    nonisolated private static func tap(into request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        nonisolated(unsafe) let request = request
        return { buffer, _ in request.append(buffer) }
    }

    private func watchForSilence() async {
        while isListening {
            try? await Task.sleep(for: .milliseconds(200))
            guard isListening else { return }
            let quiet = !transcript.isEmpty && Date().timeIntervalSince(lastTranscriptChange) > Self.silence
            if quiet || Date().timeIntervalSince(listenStarted) > Self.longestRequest {
                let sinceWords = Int(Date().timeIntervalSince(lastTranscriptChange) * 1000)
                VoiceAskLog.append(quiet ? "silence: stopping, last words \(sinceWords) ms ago" : "30 s: stopping")
                stop()
            }
        }
    }

    private func recognized(text: String?, isFinal: Bool, error: String?) {
        guard isListening || isFinishing else { return }
        if let text, text != transcript {
            if transcript.isEmpty { VoiceAskLog.append("first words") }
            transcript = text
            lastTranscriptChange = Date()
            if isListening { update(.init(phase: .listening, text: text)) }
        }
        if isFinal {
            if isFinishing { VoiceAskLog.append("final result") }
            Task { await finish() }
        } else if let error {
            VoiceAskLog.append("recognition error: \(error)")
            Task { await finish() }
        }
    }

    /// Ends the audio and waits briefly for the final result.
    private func stop() {
        guard isListening else { return }
        isListening = false
        isFinishing = true
        endAudio()
        request?.endAudio()
        Task {
            try? await Task.sleep(for: .milliseconds(1500))
            if isFinishing { VoiceAskLog.append("no final result after 1.5 s, using the last partial") }
            await finish()
        }
    }

    private func finish() async {
        guard isListening || isFinishing else { return }
        // Recording kept the app running; from here background time does, until the reply is shown.
        let background = UIApplication.shared.beginBackgroundTask(withName: "voice-ask") {
            VoiceAskLog.append("background time ran out")
        }
        defer { UIApplication.shared.endBackgroundTask(background) }
        endAudio()
        isListening = false
        isFinishing = false
        recognition?.cancel()
        recognition = nil
        request = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        let heard = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !heard.isEmpty else {
            VoiceAskLog.append("heard nothing")
            await Self.endActivity(id: activityID, state: .init(phase: .failed, text: "Didn't catch that."))
            activityID = nil
            return
        }
        VoiceAskLog.append("heard \(heard.count) characters, asking")
        isWorking = true
        let state = await answer(heard)
        isWorking = false
        showReply(state)
    }

    /// Leaves the reply in the Dynamic Island for a few seconds, then ends the activity. A press meanwhile starts a
    /// new request at once and cancels this (see `start`).
    private func showReply(_ state: VoiceAskAttributes.ContentState) {
        let id = activityID
        activityID = nil
        endReplyBackgroundTask()
        replyBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "voice-ask-reply") {
            Task { @MainActor in VoiceAskRecorder.shared.endReplyBackgroundTask() }
        }
        pendingEnd = Task {
            try? await Task.sleep(for: Self.replyShown)
            guard !Task.isCancelled else { return }
            await Self.endActivity(id: id, state: state)
            endReplyBackgroundTask()
        }
    }

    private func endReplyBackgroundTask() {
        guard replyBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(replyBackgroundTask)
        replyBackgroundTask = .invalid
    }

    /// Loads the on-device model and processes the request's system prompt and tools while the user speaks, when the
    /// request will run on the device: in the background on the CPU that's most of a request's time, and it has to
    /// fit in the background time left after recording. Waits half a second first, so the connection is known.
    private func prepareOnDeviceModel() {
        preparedAt = nil
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard isListening, let store = try? SettingsStore.shared(), OnDevice.routes(store.load()) else { return }
            let now = Date()
            preparedAt = now
            let actions = DeviceActions(insert: nil, alarms: { request in try await AlarmScheduler.shared.runNow(request) })
            let prefix = KeyboardAssistant.promptPrefix(actions: actions, surface: .actionButton, now: now)
            let segments = LFM3Prompt.segments(context: TranscriptContext(normalizing: prefix), thinking: false)
            let settings = await OnDevice.runnerSettings()
            VoiceAskLog.append("preparing the on-device model on the \(settings.gpu ? "GPU" : "CPU")")
            LlamaRunner.shared.prewarm(settings: settings, segments: segments) { result in
                Task { @MainActor in
                    switch result {
                    case let .success(seconds): VoiceAskLog.append(String(format: "on-device model prepared in %.1f s", seconds))
                    case let .failure(error): VoiceAskLog.append("preparing the on-device model failed: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    /// Runs the keyboard's assistant on `heard` and shows the reply; returns the state to end the activity with.
    private func answer(_ heard: String) async -> VoiceAskAttributes.ContentState {
        guard let id = activityID else { return .init(phase: .failed, text: "The Live Activity ended.", request: heard) }
        await Self.updateActivity(id: id, state: .init(phase: .working, text: heard))
        VoiceAskLog.append("activity shows working")
        let started = Date()
        let state: VoiceAskAttributes.ContentState
        do {
            let store = try SettingsStore.shared()
            let settings = store.load()
            guard settings.canSend(hasCredential: store.hasCredential(for: settings.account), onDeviceModelDownloaded: OnDevice.isDownloaded) else {
                throw AssistantError("Set up a model in stupid agent first.")
            }
            let actions = DeviceActions(insert: nil, alarms: { request in try await AlarmScheduler.shared.runNow(request) })
            let options = StreamOptions(headers: settings.requestHeaders(conversation: UUID()), timeout: 30)
            // The key or ChatGPT token is read per request; a ChatGPT token is refreshed here when it's about to expire.
            // With the on-device model chosen, offline or with Always set, the request runs on the downloaded model,
            // on the CPU while the app is in the background.
            // Decided once, so the log names the route the request takes.
            let onDevice = OnDevice.routes(settings)
            let streamFunction = Self.timed(OnDevice.streamFunction(
                online: authorizing(credentials: Credentials(store: store), account: { settings.account }),
                useOnDevice: { onDevice }
            ))
            VoiceAskLog.append("settings loaded, model \(onDevice ? OnDevice.model.id + " (on device)" : settings.assistantModel.id), \(Connectivity.shared.isOnline ? "online" : "offline")")
            // In the background the model runs on the CPU, which can take longer than iOS gives (about 30 s after
            // recording stops). Stop it with time to spare, so the activity says so instead of staying on working.
            outOfBackgroundTime = false
            let watchdog = onDevice ? Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    let app = UIApplication.shared
                    guard app.applicationState != .active, app.backgroundTimeRemaining < Self.backgroundReserve else { continue }
                    if self?.outOfBackgroundTime == false {
                        VoiceAskLog.append(String(format: "stopping the on-device model: %.1f s of background time left", app.backgroundTimeRemaining))
                    }
                    self?.outOfBackgroundTime = true
                    // Again until the request ends: a cancel can land on the preparation, and the request queued
                    // behind it then starts afresh.
                    LlamaRunner.shared.cancel()
                }
            } : nil
            defer { watchdog?.cancel() }
            let reply = try await KeyboardAssistant.run(
                request: heard,
                fieldText: nil,
                model: settings.assistantModel,
                options: options,
                actions: actions,
                surface: .actionButton,
                // The time the system prompt was prepared for, so the request reuses that work.
                now: onDevice ? preparedAt ?? Date() : Date(),
                streamFunction: streamFunction
            )
            VoiceAskLog.append(String(format: "answered in %.1f s", Date().timeIntervalSince(started)))
            state = .init(phase: .replied, text: reply.isEmpty ? "Done." : reply, request: heard)
        } catch {
            VoiceAskLog.append("assistant failed: \(Self.describe(error))")
            let text = outOfBackgroundTime
                ? "The on-device model needed more time than iOS allows in the background. Ask with stupid agent open, or use an online model."
                : error.localizedDescription
            state = .init(phase: .failed, text: text, request: heard)
        }
        await Self.updateActivity(id: id, state: state, alert: true)
        VoiceAskLog.append("activity shows the reply")
        return state
    }

    /// Logs each model request's timings: sent, first event, first text or tool call, and done with its tokens.
    nonisolated private static func timed(_ base: @escaping StreamFunction) -> StreamFunction {
        let counter = Mutex(0)
        return { model, context, options in
            let number = counter.withLock { count -> Int in
                count += 1
                return count
            }
            let sent = ContinuousClock.now
            await VoiceAskLog.append("request \(number): sent, \(context.messages.count) messages")
            let upstream = await base(model, context, options)
            let output = AssistantMessageEventStream()
            Task {
                var sawEvent = false
                var sawContent = false
                for await event in upstream {
                    if !sawEvent {
                        sawEvent = true
                        await VoiceAskLog.append("request \(number): first event after \(milliseconds(since: sent)) ms")
                    }
                    switch event {
                    case .textStart, .toolCallStart, .thinkingStart:
                        if !sawContent {
                            sawContent = true
                            await VoiceAskLog.append("request \(number): first content after \(milliseconds(since: sent)) ms")
                        }
                    case let .done(reason, message):
                        let tools = message.toolCalls.map(\.name).joined(separator: ", ")
                        await VoiceAskLog.append("request \(number): \(reason) after \(milliseconds(since: sent)) ms, \(message.usage.input) in / \(message.usage.output) out tokens\(tools.isEmpty ? "" : ", tools [\(tools)]")")
                    case let .error(_, message):
                        await VoiceAskLog.append("request \(number): error after \(milliseconds(since: sent)) ms: \(message.errorMessage ?? "")")
                    default:
                        break
                    }
                    output.push(event)
                }
                output.end()
            }
            return output
        }
    }

    nonisolated private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    private func endAudio() {
        guard isEngineRunning else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        isEngineRunning = false
    }

    private func fail(_ error: Error) async {
        endAudio()
        isListening = false
        isFinishing = false
        recognition?.cancel()
        recognition = nil
        request = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        await Self.endActivity(id: activityID, state: .init(phase: .failed, text: Self.describe(error)))
        activityID = nil
    }

    private func update(_ state: VoiceAskAttributes.ContentState) {
        guard let id = activityID else { return }
        Task { await Self.updateActivity(id: id, state: state) }
    }

    nonisolated private static func endAllActivities() async {
        for stale in Activity<VoiceAskAttributes>.activities {
            await stale.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// With `alert`, the Dynamic Island expands to show the new state (and the Lock Screen lights up).
    nonisolated private static func updateActivity(id: String, state: VoiceAskAttributes.ContentState, alert: Bool = false) async {
        guard let activity = Activity<VoiceAskAttributes>.activities.first(where: { $0.id == id }) else { return }
        let content = ActivityContent(state: state, staleDate: nil)
        if alert {
            let configuration = AlertConfiguration(title: "stupid agent", body: "\(state.text)", sound: .default)
            await activity.update(content, alertConfiguration: configuration)
        } else {
            await activity.update(content)
        }
    }

    /// Ends it showing `state`, which stays on the Lock Screen for a minute.
    nonisolated private static func endActivity(id: String?, state: VoiceAskAttributes.ContentState) async {
        guard let activity = Activity<VoiceAskAttributes>.activities.first(where: { $0.id == id }) else { return }
        await activity.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: .after(.now + 60))
    }

    nonisolated private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(error.localizedDescription) (\(ns.domain) \(ns.code))"
    }

    private static func describe(_ state: UIApplication.State) -> String {
        switch state {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
    }
}

/// A short on-device log of voice requests, shown in Settings, for diagnosing background starts on a device. It
/// holds no transcripts or replies, only steps, timings and errors.
@MainActor
enum VoiceAskLog {
    private static let maxLines = 300
    /// When the current request's intent ran; each line after it carries the milliseconds since.
    static var origin: ContinuousClock.Instant?

    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("voice-ask.log")
    }

    static func append(_ line: String) {
        let stamp = Date().formatted(.dateTime.month(.abbreviated).day().hour().minute().second())
        var lines = read()
        let offset = origin.map { start -> String in
            let elapsed = ContinuousClock.now - start
            return "+\(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000) ms  "
        } ?? ""
        lines.append("\(stamp)  \(offset)\(line)")
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            assertionFailure("voice ask log write failed: \(error)")
        }
    }

    static func read() -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty else { return [] }
        return text.components(separatedBy: "\n")
    }

    static func clear() {
        try? FileManager.default.removeItem(at: url)
    }
}

#if DEBUG
struct VoiceAskLogView: View {
    @State private var lines = VoiceAskLog.read()
    @State private var confirmingClear = false

    var body: some View {
        List {
            ForEach(Array(lines.enumerated().reversed()), id: \.offset) { _, line in
                Text(line).textSelection(.enabled)
            }
        }
        .navigationTitle("Voice Request Log")
        .overlay {
            if lines.isEmpty {
                ContentUnavailableView("No Voice Requests", systemImage: "waveform", description: Text("Requests made with the Action Button show here."))
            }
        }
        .refreshable { lines = VoiceAskLog.read() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                ShareLink(item: lines.joined(separator: "\n"))
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Clear", role: .destructive) { confirmingClear = true }
            }
        }
        .alert("Clear the log?", isPresented: $confirmingClear) {
            Button("Clear", role: .destructive) {
                VoiceAskLog.clear()
                lines = []
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}
#endif
#endif
