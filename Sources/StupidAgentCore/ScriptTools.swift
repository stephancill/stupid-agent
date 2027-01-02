import Foundation
import PiAgent
import PiAI
import PiTools

/// Runs JavaScript with access to the iOS SDK. The app's NativeScript runtime implements it (`StupidAgentNative`);
/// tests use a fake.
public protocol ScriptRuntime: Sendable {
    /// Runs `source` as the body of an async function and returns what it returned or threw.
    func run(source: String, timeout: Duration) async throws -> ScriptRun
}

/// One script run: its `host.log` lines and its JSON result or error.
public struct ScriptRun: Sendable, Equatable {
    public var ok: Bool
    /// The returned value as JSON, or the error as JSON when `ok` is false.
    public var json: String
    public var logs: [String]

    public init(ok: Bool, json: String, logs: [String]) {
        self.ok = ok
        self.json = json
        self.logs = logs
    }
}

/// The name of the tool that runs arbitrary scripts. Every run is reviewed first (`ActionReviewer`).
public let iosToolName = "ios"

/// `ios`: runs JavaScript in the app's NativeScript runtime, which can call any Objective-C or C API of the iOS SDK.
public func iosTool(runtime: any ScriptRuntime) -> AgentTool {
    AgentTool(
        name: iosToolName,
        label: "Run on \(ThisDevice.name)",
        description: """
        Run JavaScript on the \(ThisDevice.name) with access to the iOS SDK through NativeScript: any Objective-C class, method, \
        constant and C function, such as UIDevice, CLLocationManager, EKEventStore, UNUserNotificationCenter, \
        NSFileManager, NSUserDefaults or sqlite3_open. Say what the run does in purpose, which the user sees, and do \
        everything a request needs in one run rather than several. \
        The code is the body of an async function: await promises and return a JSON-serialisable value. \
        Selectors join their parts in camel case (requestAuthorizationWithOptionsCompletionHandler); properties, \
        class properties included, are read without calling them (UIDevice.currentDevice.name). Check names with \
        ios_api first instead of guessing. Create objects with Class.new(). For a delegate, \
        host.delegate(SomeDelegate, { methodName(...) {} }) returns a retained instance; keep managers alive with \
        host.retain(obj). Pass out-pointers as new interop.Reference(). host.log(...) prints a line; host.workspace is \
        the workspace folder's path. Beyond the SDK metadata, host.native(method, params) reaches the C and \
        Objective-C runtime: native.symbol {name, framework?} → {address}, native.call {fn, ret, args} (a C function, \
        pointer and integer arguments), native.msgSend {target, selector, ret, args} (any selector, including \
        protocols the runtime doesn't know; args are {t: ptr|i64|u64|i32|u32|cstr|sel|cls|protocol|block|obj, \
        v: 0x… hex or value}; obj takes {kind: nsdata, base64} or {kind: nsstring, v}), native.protocol {name, framework?} \
        → {address}, native.protocolMethodTypes, native.object/string/data/kvc {address}, native.alloc {size} → \
        {address}, native.readMemory/writeMemory {address, length|base64}, native.block {signature, arity} → {address, \
        slot} (a void block with that type signature whose arguments native.takeBlockArgs {slot} returns). \
        Promises beyond the SDK: host.download(url, {path, method, headers, body}) \
        (without path it returns the text; {{secret:name}} in the url, headers or body is filled in with a saved \
        credential as it's sent, and secret: "name=field" saves that field of a JSON response as one instead of \
        returning it), host.ssh.run(destination, command) for {stdout, stderr, exitCode} on \
        another computer with the app's key, host.ssh.download(destination, remotePath, path), \
        host.ssh.upload(path, destination, remotePath), and host.exec(commandLine) for the shell tool's programs. A permission prompt only appears for permissions the app declares; wait for the \
        delegate's answer before using the API. Example, the current location:
        const m = host.retain(CLLocationManager.new());
        const c = await new Promise((resolve, reject) => {
          m.delegate = host.delegate(CLLocationManagerDelegate, {
            locationManagerDidChangeAuthorization(x) {
              const s = x.authorizationStatus; // 0 not asked, 1 restricted, 2 denied, 3 always, 4 when in use
              if (s === 1 || s === 2) reject(new Error("Location access is off")); else if (s > 2) x.requestLocation();
            },
            locationManagerDidUpdateLocations(x, locations) { resolve(locations.lastObject.coordinate); },
            locationManagerDidFailWithError(x, e) { reject(new Error(e.localizedDescription)); },
          });
          if (m.authorizationStatus === 0) m.requestWhenInUseAuthorization();
        });
        return { latitude: c.latitude, longitude: c.longitude };
        """,
        parameters: ["type": "object", "properties": [
            "purpose": ["type": "string", "description": "One sentence telling the user what the run does"],
            "code": ["type": "string", "description": "The body of an async function"],
            "timeout": ["type": "number", "description": "Seconds to wait for the result (default 30, at most 120)"],
        ], "required": ["purpose", "code"]]
    ) { _, arguments, _ in
        let code = arguments["code"]?.stringValue ?? ""
        let timeout = min(120, max(1, arguments["timeout"]?.doubleValue ?? 30))
        let run = try await runtime.run(source: code, timeout: .seconds(timeout))
        return scriptToolResult(run)
    }
}

/// Scripts left in `tools/` from when saved scripts were tools of their own. They no longer load: each is reported so
/// the agent can move it to `commands/` rather than the tool vanishing without a word.
func legacySavedToolProblems(workspace: Workspace) -> [String] {
    guard
        let directory = try? workspace.resolve(AgentFiles.legacyToolsDirectory),
        let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
    else { return [] }
    return names.sorted().filter { $0.hasSuffix(".js") }.map { file in
        "\(AgentFiles.legacyToolsDirectory)/\(file): saved tools are now saved commands, so this no longer loads. "
            + "Load the commands skill, save it as \(AgentFiles.commandsDirectory)/\(file) (it reads argv, an array of strings, instead of args), "
            + "then remove the old file with the ios tool."
    }
}

/// A run as the model sees it: log lines, then the result or the error.
func scriptToolResult(_ run: ScriptRun) -> AgentToolResult {
    var sections: [String] = []
    if !run.logs.isEmpty { sections.append("Log:\n" + run.logs.joined(separator: "\n")) }
    sections.append((run.ok ? "Result: " : "Error: ") + run.json)
    let (text, truncated) = truncateForModel(sections.joined(separator: "\n\n"))
    return AgentToolResult(text: truncated ? text + "\n\n[Output truncated.]" : text, isError: !run.ok)
}
