// The runtime links NativeScript, which exists on iOS only; on macOS (`swift test`) this target compiles empty.
#if os(iOS)
import Foundation
import NativeScriptShim
import StupidAgentCore

/// The `ScriptRuntime` behind the `ios` tool: NativeScript's V8 runtime with its default metadata, which makes every
/// Objective-C and C API of the iOS SDK callable from JavaScript.
///
/// The runtime lives on the main thread, so scripts can use UIKit and receive delegate callbacks on the main run loop.
/// Scripts and the app talk over `NSNotificationCenter` (in the default metadata), so the app exposes no classes of
/// its own to JavaScript.
public struct NativeScriptRuntime: ScriptRuntime {
    private let engine: NativeScriptEngine

    /// `workspace` is the folder scripts see as `host.workspace`.
    @MainActor public init(workspace: URL) {
        engine = NativeScriptEngine(workspace: workspace)
    }

    public func run(source: String, timeout: Duration) async throws -> ScriptRun {
        try await engine.run(source: source, timeout: timeout)
    }
}

/// Why a run produced no result.
public enum NativeScriptError: Error, LocalizedError {
    case timedOut(Duration)
    case badEvent(String)

    public var errorDescription: String? {
        switch self {
        case let .timedOut(duration):
            "The script didn't finish within \(duration.components.seconds) seconds. Code still running keeps going in the background; a synchronous endless loop freezes the app."
        case let .badEvent(raw):
            "The script runtime sent an unreadable event: \(raw.prefix(200))"
        }
    }
}

@MainActor
final class NativeScriptEngine {
    private static let runName = Notification.Name("StupidAgentScriptRun")
    private static let eventName = Notification.Name("StupidAgentScriptEvent")

    private let workspace: URL
    private var runtime: NativeScript?
    private var observer: NSObjectProtocol?
    private var running = false
    private var current: (id: String, logs: [String], continuation: CheckedContinuation<ScriptRun, Error>)?

    init(workspace: URL) {
        self.workspace = workspace
    }

    /// Runs one script at a time: they share the main thread and the log.
    func run(source: String, timeout: Duration) async throws -> ScriptRun {
        try start()
        while running {
            try await Task.sleep(for: .milliseconds(20))
        }
        running = true
        defer { running = false }

        let id = UUID().uuidString
        let wrapped = """
            (async () => {
            \(source)
            })().then(
              (value) => host.__finish(\(Self.jsString(id)), true, value),
              (error) => host.__finish(\(Self.jsString(id)), false, host.describeError(error))
            );
            """
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                current = (id, [], continuation)
                Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.finish(id: id, with: .failure(NativeScriptError.timedOut(timeout)))
                }
                // Synchronous: the script runs until its first await, and may finish, before this returns.
                NotificationCenter.default.post(name: Self.runName, object: nil, userInfo: ["id": id, "source": wrapped])
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id: id, with: .failure(CancellationError())) }
        }
    }

    private func start() throws {
        guard runtime == nil else { return }
        let baseDir = try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("NativeScript", isDirectory: true)
        let appDir = baseDir.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        try #"{ "main": "index.js" }"#.write(
            to: appDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try mainModule.write(to: appDir.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)

        let config = Config()
        config.baseDir = baseDir.path
        config.applicationPath = "app"
        config.logToSystemConsole = true
        config.isDebug = false

        observer = NotificationCenter.default.addObserver(forName: Self.eventName, object: nil, queue: nil) { [weak self] note in
            let raw = note.userInfo?["json"] as? String ?? ""
            MainActor.assumeIsolated { self?.handle(raw: raw) }
        }
        let ns = NativeScript(config: config)
        runtime = ns
        // Runs app/index.js. It never calls UIApplicationMain, so this returns once the module has evaluated, leaving
        // its run observer subscribed. (`runScriptString`, Swift's `run(_:runLoop:)`, crashes in NativeScript 9.1.)
        ns.runMainApplication()
    }

    private func handle(raw: String) {
        guard
            let event = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
            let type = event["type"] as? String
        else {
            if let id = current?.id { finish(id: id, with: .failure(NativeScriptError.badEvent(raw))) }
            return
        }
        switch type {
        case "log":
            current?.logs.append(event["message"] as? String ?? "")
        case "finish":
            guard let id = event["id"] as? String else { return }
            let value = event["value"] ?? NSNull()
            let json = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "null"
            finish(id: id, with: .success((event["ok"] as? Bool ?? false, json)))
        default:
            break
        }
    }

    /// Ends the run `id` once; later results for it (after a timeout or cancel) are ignored.
    private func finish(id: String, with result: Result<(ok: Bool, json: String), Error>) {
        guard let run = current, run.id == id else { return }
        current = nil
        switch result {
        case let .success((ok, json)): run.continuation.resume(returning: ScriptRun(ok: ok, json: json, logs: run.logs))
        case let .failure(error): run.continuation.resume(throwing: error)
        }
    }

    private static func jsString(_ value: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// The runtime's main module: the `host` API every script sees, and the observer that evaluates each script.
    private var mainModule: String {
        """
        globalThis.__keep = globalThis.__keep || new Set();
        globalThis.host = {
          workspace: \(Self.jsString(workspace.path)),
          emit(event) {
            NSNotificationCenter.defaultCenter.postNotificationNameObjectUserInfo(
              "StupidAgentScriptEvent", null,
              NSDictionary.dictionaryWithObjectForKey(JSON.stringify(event), "json"));
          },
          log(...parts) {
            const message = parts.map((p) => typeof p === "string" ? p : JSON.stringify(p)).join(" ");
            host.emit({ type: "log", message });
          },
          // Keeps native objects (delegates, managers) alive across awaits until released.
          retain(obj) { __keep.add(obj); return obj; },
          release(obj) { __keep.delete(obj); },
          // A retained instance of a JavaScript class implementing an Objective-C protocol.
          delegate(protocol, methods) {
            const Delegate = NSObject.extend(methods, { protocols: [protocol] });
            return host.retain(Delegate.new());
          },
          describeError(error) {
            if (error && error.nativeException) {
              return { message: String(error.message), domain: error.domain, code: error.code };
            }
            return { message: String(error && error.message || error), stack: error && error.stack };
          },
          __finish(id, ok, value) {
            let safe;
            try { safe = JSON.parse(JSON.stringify(value === undefined ? null : value)); }
            catch (e) { ok = false; safe = { message: "The result isn't JSON-serialisable: " + e.message }; }
            host.emit({ type: "finish", id, ok, value: safe });
          },
        };
        globalThis.__runObserver = NSNotificationCenter.defaultCenter.addObserverForNameObjectQueueUsingBlock(
          "StupidAgentScriptRun", null, null, (note) => {
            const id = String(note.userInfo.objectForKey("id"));
            try { (0, eval)(String(note.userInfo.objectForKey("source"))); }
            catch (e) { host.__finish(id, false, host.describeError(e)); }
          });
        """
    }
}
#endif
