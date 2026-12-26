// The runtime links NativeScript, which exists on iOS only; on macOS (`swift test`) this target compiles empty.
#if os(iOS)
import Foundation
import NativeScriptShim
import PiAI
import StupidAgentCore
import UIKit

/// The `ScriptRuntime` behind the `ios` tool: NativeScript's V8 runtime with its default metadata, which makes every
/// Objective-C and C API of the iOS SDK callable from JavaScript.
///
/// The runtime lives on the main thread, so scripts can use UIKit and receive delegate callbacks on the main run loop.
/// Scripts and the app talk over `NSNotificationCenter` (in the default metadata), so the app exposes no classes of
/// its own to JavaScript.
public struct NativeScriptRuntime: ScriptRuntime {
    private let engine: NativeScriptEngine

    /// `workspace` is the folder scripts see as `host.workspace`; `functions` are what `host.call` reaches.
    @MainActor public init(workspace: URL, functions: [String: ScriptHostFunction] = [:]) {
        engine = NativeScriptEngine(workspace: workspace, functions: functions)
    }

    public func run(source: String, timeout: Duration) async throws -> ScriptRun {
        try await engine.run(source: source, timeout: timeout)
    }

    /// Runs a saved view's script with `ui` defined. `controller` is the view it returned, nil when the run failed;
    /// pass `id` to `closeView` once the view is dismissed.
    @MainActor public func makeView(source: String, name: String, timeout: Duration) async throws -> NativeView {
        try await engine.makeView(source: source, name: name, timeout: timeout)
    }

    /// Lets the view's script stop its timers and run its close handlers, and drops what it kept alive.
    @MainActor public func closeView(id: String) {
        NotificationCenter.default.post(name: NativeScriptEngine.viewClosedName, object: nil, userInfo: ["id": id])
    }

    /// What scripts logged outside a run since the last call, such as a view's handlers and their errors.
    @MainActor public func takeLogs() -> [String] {
        engine.takeStrayLogs()
    }
}

/// A built view: the controller to present (nil if the script failed) and the run's log and result.
public struct NativeView {
    public let id: String
    public let controller: UIViewController?
    public let run: ScriptRun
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
    /// The answer to a `host.call`, posted back to the script.
    private static let replyName = Notification.Name("StupidAgentHostReply")
    /// A view script posts its controller as the notification's object.
    private static let viewName = Notification.Name("StupidAgentScriptView")
    static let viewClosedName = Notification.Name("StupidAgentViewClosed")

    private let workspace: URL
    private let functions: [String: ScriptHostFunction]
    private var runtime: NativeScript?
    private var observer: NSObjectProtocol?
    private var viewObserver: NSObjectProtocol?
    /// Controllers view scripts returned, by run id, until their run finishes.
    private var builtViews: [String: UIViewController] = [:]
    private var running = false
    private var current: (id: String, logs: [String], continuation: CheckedContinuation<ScriptRun, Error>)?
    /// Logs that came while no run was going: a shown view's handlers. Kept for the agent's `use_view`, the newest.
    private var strayLogs: [String] = []
    private static let strayLogLimit = 100

    init(workspace: URL, functions: [String: ScriptHostFunction]) {
        self.workspace = workspace
        self.functions = functions
    }

    func run(source: String, timeout: Duration) async throws -> ScriptRun {
        let id = UUID().uuidString
        let wrapped = """
            (async () => {
            \(source)
            })().then(
              (value) => host.__finish(\(Self.jsString(id)), true, value),
              (error) => host.__finish(\(Self.jsString(id)), false, host.describeError(error))
            );
            """
        return try await execute(id: id, wrapped: wrapped, timeout: timeout)
    }

    /// Runs a view script: `ui` is in scope, and what the script returns goes to `host.__presentView`, which posts the
    /// controller and then finishes the run.
    func makeView(source: String, name: String, timeout: Duration) async throws -> NativeView {
        let id = UUID().uuidString
        let wrapped = """
            (async () => {
            const ui = host.ui(\(Self.jsString(id)), \(Self.jsString(name)));
            const __view = await (async () => {
            \(source)
            })();
            host.__presentView(\(Self.jsString(id)), ui, __view);
            })().catch((error) => {
              host.__closeView(\(Self.jsString(id)));
              host.__finish(\(Self.jsString(id)), false, host.describeError(error));
            });
            """
        let run: ScriptRun
        do {
            run = try await execute(id: id, wrapped: wrapped, timeout: timeout)
        } catch {
            builtViews[id] = nil
            NotificationCenter.default.post(name: Self.viewClosedName, object: nil, userInfo: ["id": id])
            throw error
        }
        let controller = builtViews.removeValue(forKey: id)
        return NativeView(id: id, controller: run.ok ? controller : nil, run: run)
    }

    /// Runs one script at a time: they share the main thread and the log.
    private func execute(id: String, wrapped: String, timeout: Duration) async throws -> ScriptRun {
        try start()
        while running {
            try await Task.sleep(for: .milliseconds(20))
        }
        running = true
        defer { running = false }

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
        viewObserver = NotificationCenter.default.addObserver(forName: Self.viewName, object: nil, queue: nil) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String, let controller = note.object as? UIViewController else { return }
            MainActor.assumeIsolated { self?.builtViews[id] = controller }
        }
        let ns = NativeScript(config: config)
        runtime = ns
        // Runs app/index.js. It never calls UIApplicationMain, so this returns once the module has evaluated, leaving
        // its run observer subscribed. (`runScriptString`, Swift's `run(_:runLoop:)`, crashes in NativeScript 9.1.)
        ns.runMainApplication()
    }

    func takeStrayLogs() -> [String] {
        defer { strayLogs = [] }
        return strayLogs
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
            let message = event["message"] as? String ?? ""
            if current != nil {
                current?.logs.append(message)
            } else {
                strayLogs.append(message)
                if strayLogs.count > Self.strayLogLimit { strayLogs.removeFirst(strayLogs.count - Self.strayLogLimit) }
            }
        case "finish":
            guard let id = event["id"] as? String else { return }
            let value = event["value"] ?? NSNull()
            let json = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "null"
            finish(id: id, with: .success((event["ok"] as? Bool ?? false, json)))
        case "call":
            guard let id = event["id"] as? String, let name = event["method"] as? String else { return }
            call(id: id, name: name, params: event["params"] ?? NSNull())
        default:
            break
        }
    }

    /// Runs a `host.call` and posts its answer. Calls can outlive their run (a timed-out script); the answer then
    /// settles a promise nobody waits for.
    private func call(id: String, name: String, params: Any) {
        guard let function = functions[name] else {
            reply(id: id, ok: false, value: .string("host.call: there's no function \(name)."))
            return
        }
        let decoded = (try? JSONSerialization.data(withJSONObject: params, options: .fragmentsAllowed))
            .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) } ?? .null
        Task { [weak self] in
            do {
                let value = try await function(decoded)
                self?.reply(id: id, ok: true, value: value)
            } catch {
                self?.reply(id: id, ok: false, value: .string(error.localizedDescription))
            }
        }
    }

    private func reply(id: String, ok: Bool, value: JSONValue) {
        let message: JSONValue = ["id": .string(id), "ok": .bool(ok), "value": value]
        let json = (try? JSONEncoder().encode(message)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        NotificationCenter.default.post(name: Self.replyName, object: nil, userInfo: ["json": json])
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
          // Calls the app (SSH, downloads, the shell); resolves with the answer or rejects with its error.
          __calls: new Map(),
          __callCount: 0,
          call(method, params) {
            return new Promise((resolve, reject) => {
              const id = String(++host.__callCount);
              host.__calls.set(id, { resolve, reject });
              host.emit({ type: "call", id, method, params: params === undefined ? null : params });
            });
          },
          download(url, options) { return host.call("download", Object.assign({ url }, options || {})); },
          // host.native(method, params) reaches the C and Objective-C runtime beyond the SDK metadata: native.symbol,
          // native.call, native.msgSend, native.protocol and the rest of NativeBridge's methods.
          native(method, params) { return host.call("native." + method, params === undefined ? {} : params); },
          exec(command, options) { return host.call("exec", Object.assign({ command }, options || {})); },
          ssh: {
            run(destination, command, options) { return host.call("ssh.run", Object.assign({ destination, command }, options || {})); },
            download(destination, remotePath, path, options) { return host.call("ssh.download", Object.assign({ destination, remotePath, path }, options || {})); },
            upload(path, destination, remotePath, options) { return host.call("ssh.upload", Object.assign({ path, destination, remotePath }, options || {})); },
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
        globalThis.__replyObserver = NSNotificationCenter.defaultCenter.addObserverForNameObjectQueueUsingBlock(
          "StupidAgentHostReply", null, null, (note) => {
            const reply = JSON.parse(String(note.userInfo.objectForKey("json")));
            const pending = host.__calls.get(reply.id);
            if (!pending) return;
            host.__calls.delete(reply.id);
            if (reply.ok) pending.resolve(reply.value); else pending.reject(new Error(reply.value));
          });
        globalThis.__runObserver = NSNotificationCenter.defaultCenter.addObserverForNameObjectQueueUsingBlock(
          "StupidAgentScriptRun", null, null, (note) => {
            const id = String(note.userInfo.objectForKey("id"));
            try { (0, eval)(String(note.userInfo.objectForKey("source"))); }
            catch (e) { host.__finish(id, false, host.describeError(e)); }
          });
        \(viewLibrary)
        """
    }
}
#endif
