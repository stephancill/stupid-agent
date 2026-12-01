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

/// The name of the tool that runs arbitrary scripts. Runs ask the user first only when "Ask Before Running Code" is on.
public let iosToolName = "ios"

/// `ios`: runs JavaScript in the app's NativeScript runtime, which can call any Objective-C or C API of the iOS SDK.
public func iosTool(runtime: any ScriptRuntime) -> AgentTool {
    AgentTool(
        name: iosToolName,
        label: "Run on iPhone",
        description: """
        Run JavaScript on the iPhone with access to the iOS SDK through NativeScript: any Objective-C class, method, \
        constant and C function, such as UIDevice, CLLocationManager, EKEventStore, UNUserNotificationCenter, \
        NSFileManager, NSUserDefaults or sqlite3_open. Say what the run does in purpose, which the user sees, and do \
        everything a request needs in one run rather than several. \
        The code is the body of an async function: await promises and return a JSON-serialisable value. \
        Selectors join their parts in camel case (requestAuthorizationWithOptionsCompletionHandler); properties, \
        class properties included, are read without calling them (UIDevice.currentDevice.name). Check names with \
        ios_api first instead of guessing. Create objects with Class.new(). For a delegate, \
        host.delegate(SomeDelegate, { methodName(...) {} }) returns a retained instance; keep managers alive with \
        host.retain(obj). Pass out-pointers as new interop.Reference(). host.log(...) prints a line; host.workspace is \
        the workspace folder's path. Promises beyond the SDK: host.download(url, {path, method, headers, body}) \
        (without path it returns the text), host.ssh.run(destination, command) for {stdout, stderr, exitCode} on \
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

/// A script saved in `tools/<name>.js`, run as a tool of its own without asking: its code was approved when it was
/// saved, because changes under `tools/` always ask.
///
/// The file's first line declares the tool: `// tool: {"description": "...", "parameters": {JSON schema}}`. The rest
/// is the body of an async function that reads its arguments from `args`.
public struct SavedScript: Sendable, Equatable {
    public var name: String
    public var description: String
    public var parameters: JSONValue
    public var body: String

    public static let headerPrefix = "// tool:"

    /// Parses a saved script, or explains why it isn't one.
    public static func parse(name: String, source: String) throws -> SavedScript {
        guard name.range(of: "^[a-z][a-z0-9_]{0,63}$", options: .regularExpression) != nil else {
            throw WorkspaceError("tools/\(name).js: tool names are lowercase letters, digits and underscores, starting with a letter")
        }
        let lines = source.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = lines.first, first.hasPrefix(headerPrefix) else {
            throw WorkspaceError("tools/\(name).js: the first line must be \(headerPrefix) {\"description\": ..., \"parameters\": {...}}")
        }
        let header = first.dropFirst(headerPrefix.count)
        guard
            let object = try? JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: Any],
            let description = object["description"] as? String, !description.isEmpty
        else {
            throw WorkspaceError("tools/\(name).js: the \(headerPrefix) line isn't JSON with a description")
        }
        let schema = object["parameters"] ?? ["type": "object", "properties": [String: Any]()]
        guard
            let schemaData = try? JSONSerialization.data(withJSONObject: schema),
            let parameters = try? JSONDecoder().decode(JSONValue.self, from: schemaData),
            case .object = parameters
        else {
            throw WorkspaceError("tools/\(name).js: parameters must be a JSON schema object")
        }
        return SavedScript(
            name: name, description: description, parameters: parameters,
            body: lines.count > 1 ? String(lines[1]) : "")
    }

    /// The source a run executes: the arguments as `args`, then the body.
    public func source(arguments: JSONObject) throws -> String {
        let data = try JSONEncoder().encode(arguments)
        return "const args = \(String(decoding: data, as: UTF8.self));\n\(body)"
    }
}

/// The tools saved in the workspace's `tools/` folder, sorted by name. A script that doesn't parse, or whose name is
/// taken by another tool, is reported in `problems` rather than dropped silently, so the agent can fix it.
public func savedScriptTools(
    workspace: Workspace, runtime: any ScriptRuntime, reservedNames: Set<String>
) -> (tools: [AgentTool], problems: [String]) {
    guard
        let directory = try? workspace.resolve(AgentFiles.toolsDirectory),
        let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
    else { return ([], []) }
    var tools: [AgentTool] = []
    var problems: [String] = []
    for file in names.sorted() where file.hasSuffix(".js") {
        let name = String(file.dropLast(3))
        do {
            guard !reservedNames.contains(name) else {
                throw WorkspaceError("tools/\(file): \(name) is a built-in tool's name; rename the file")
            }
            let source = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
            let script = try SavedScript.parse(name: name, source: source)
            tools.append(AgentTool(
                name: script.name,
                label: script.name,
                description: "\(script.description) (Saved script tools/\(file).)",
                parameters: script.parameters
            ) { _, arguments, _ in
                let run = try await runtime.run(source: try script.source(arguments: arguments), timeout: .seconds(60))
                return scriptToolResult(run)
            })
        } catch {
            problems.append(error.localizedDescription)
        }
    }
    return (tools, problems)
}

/// A run as the model sees it: log lines, then the result or the error.
func scriptToolResult(_ run: ScriptRun) -> AgentToolResult {
    var sections: [String] = []
    if !run.logs.isEmpty { sections.append("Log:\n" + run.logs.joined(separator: "\n")) }
    sections.append((run.ok ? "Result: " : "Error: ") + run.json)
    let (text, truncated) = truncateForModel(sections.joined(separator: "\n\n"))
    return AgentToolResult(text: truncated ? text + "\n\n[Output truncated.]" : text, isError: !run.ok)
}
