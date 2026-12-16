// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import Foundation
import Speech
import StupidAgentCore
import Synchronization

/// Turns a voice message recorded in a chat into the text that is sent.
enum VoiceTranscriber {
    static func transcribe(_ url: URL) async throws -> String {
        guard await authorize() else {
            throw AssistantError("Allow speech recognition for stupid agent in the Settings app to send voice messages.")
        }
        guard let recognizer = SFSpeechRecognizer() ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")), recognizer.isAvailable else {
            throw AssistantError("Speech recognition is unavailable right now.")
        }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.addsPunctuation = true
        request.taskHint = .dictation
        // Apple's servers take about a minute of audio; on the device there is no limit.
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        let text = try await recognize(request, with: recognizer)
        guard !text.isEmpty else { throw AssistantError("No speech was heard in the recording.") }
        return text
    }

    private static func authorize() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in continuation.resume(returning: status == .authorized) }
        }
    }

    private static func recognize(_ request: SFSpeechRecognitionRequest, with recognizer: SFSpeechRecognizer) async throws -> String {
        let state = Mutex<(spoken: SpokenText, continuation: CheckedContinuation<String, Error>?)>((SpokenText(), nil))
        return try await withCheckedThrowingContinuation { continuation in
            state.withLock { $0.continuation = continuation }
            recognizer.recognitionTask(with: request) { @Sendable result, error in
                state.withLock { state in
                    // Only a finished stretch has metadata; the results before it are guesses at the same words.
                    if let result, result.isFinal || result.speechRecognitionMetadata != nil {
                        state.spoken.add(result.bestTranscription.formattedString, start: result.bestTranscription.segments.first?.timestamp ?? 0)
                    }
                    if let error, !isNoSpeech(error) {
                        state.continuation?.resume(throwing: error)
                    } else if error != nil || result?.isFinal == true {
                        state.continuation?.resume(returning: state.spoken.text)
                    } else {
                        return
                    }
                    state.continuation = nil
                }
            }
        }
    }

    private static func isNoSpeech(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "kAFAssistantErrorDomain" && error.code == 1110
    }
}
#endif
