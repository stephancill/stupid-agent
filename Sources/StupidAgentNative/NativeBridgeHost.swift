// The `host.native` host functions: a JSON bridge from the ios tool's scripts to the C and Objective-C runtime.
// NativeBridge.mm does the work; this file moves JSON in and out.
#if os(iOS)
import Foundation
import NativeBridge
import PiAI
import StupidAgentCore

/// One `host.call("native.<method>", params)` entry per NativeBridge method.
public func nativeBridgeHostFunctions() -> [String: ScriptHostFunction] {
    let methods = [
        "symbol", "call", "msgSend", "object", "data", "string", "kvc", "protocol", "protocolMethodTypes",
        "alloc", "free", "readMemory", "writeMemory", "block", "takeBlockArgs",
    ]
    var functions: [String: ScriptHostFunction] = [:]
    for method in methods {
        functions["native." + method] = { params in
            try runNativeBridge(method: method, params: params)
        }
    }
    return functions
}

/// Turns the script's JSON parameters into Foundation objects, runs the bridge method and returns its JSON result.
private func runNativeBridge(method: String, params: JSONValue) throws -> JSONValue {
    let encoded = try JSONEncoder().encode(params)
    let object = (try? JSONSerialization.jsonObject(with: encoded, options: [.fragmentsAllowed])) ?? [:]
    var message: NSString?
    guard let result = NBRun(method, (object as? [String: Any]) ?? [:], &message) else {
        throw NSError(domain: "NativeBridge", code: 1, userInfo: [
            NSLocalizedDescriptionKey: (message as String?) ?? "The native bridge call failed.",
        ])
    }
    let data = try JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed])
    return try JSONDecoder().decode(JSONValue.self, from: data)
}
#endif
