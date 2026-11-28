import Foundation
import ObjectiveC
import PiAgent
import PiAI
import PiTools

/// `ios_api`: looks up an Objective-C class or protocol in the running process and lists its members under the names
/// NativeScript gives them in JavaScript, so `ios` scripts call real APIs instead of guessed ones. It reads the
/// Objective-C runtime of the device itself, so it matches the installed iOS exactly; C functions and constants aren't
/// covered.
public func iosAPITool() -> AgentTool {
    AgentTool(
        name: "ios_api",
        label: "Look up iOS API",
        description: """
        Look up an iOS Objective-C class or protocol and list its properties and methods with the JavaScript names to \
        use in ios scripts. Give an exact name (UIDevice, CLLocationManager, CLLocationManagerDelegate) for its \
        members, or part of a name to find classes and protocols. Classes of a framework the app hasn't loaded yet \
        appear after you name the framework (CoreLocation, EventKit, Contacts, HealthKit).
        """,
        parameters: ["type": "object", "properties": [
            "name": ["type": "string", "description": "A class or protocol name, or part of one to search"],
            "framework": ["type": "string", "description": "A system framework to load first, such as CoreLocation"],
        ], "required": ["name"]]
    ) { _, arguments, _ in
        if let framework = arguments["framework"]?.stringValue, !framework.isEmpty {
            try loadSystemFramework(framework)
        }
        let name = (arguments["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { throw WorkspaceError("Give a class or protocol name.") }
        let (text, truncated) = truncateForModel(describeObjCAPI(name))
        return AgentToolResult(text: truncated ? text + "\n\n[Output truncated.]" : text)
    }
}

/// Loads a system framework by name, so its classes register with the Objective-C runtime.
func loadSystemFramework(_ name: String) throws {
    guard name.range(of: "^[A-Za-z][A-Za-z0-9]*$", options: .regularExpression) != nil else {
        throw WorkspaceError("\(name) isn't a framework name.")
    }
    for directory in ["/System/Library/Frameworks", "/System/Library/PrivateFrameworks"] {
        if dlopen("\(directory)/\(name).framework/\(name)", RTLD_NOW) != nil { return }
    }
    throw WorkspaceError("Couldn't load the \(name) framework.")
}

/// The JavaScript name NativeScript gives a selector: its parts joined in camel case, without colons.
public func nativeScriptName(selector: String) -> String {
    let parts = selector.split(separator: ":", omittingEmptySubsequences: true)
    guard let first = parts.first else { return selector }
    return String(first) + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
}

/// The members of an exact class or protocol, or the classes and protocols whose names contain `name`.
func describeObjCAPI(_ name: String) -> String {
    if let cls = NSClassFromString(name) {
        return describeClass(cls)
    }
    if let proto = objc_getProtocol(name) {
        return describeProtocol(proto, name: name)
    }
    let needle = name.lowercased()
    var classes: [String] = []
    var count: UInt32 = 0
    // Names only: reading some classes (proxies) as Swift classes traps, and names don't realize them.
    var classNames = Set<String>()
    var imageCount: UInt32 = 0
    do {
        let images = objc_copyImageNames(&imageCount)
        for imageIndex in 0 ..< Int(imageCount) {
            var classCount: UInt32 = 0
            guard let names = objc_copyClassNamesForImage(images[imageIndex], &classCount) else { continue }
            for index in 0 ..< Int(classCount) {
                let className = String(cString: names[index])
                if !className.hasPrefix("_"), className.lowercased().contains(needle) { classNames.insert(className) }
            }
            free(UnsafeMutableRawPointer(names))
        }
        free(UnsafeMutableRawPointer(images))
    }
    classes = Array(classNames)
    var protocols: [String] = []
    if let list = objc_copyProtocolList(&count) {
        for index in 0 ..< Int(count) {
            let protocolName = NSStringFromProtocol(list[index])
            if !protocolName.hasPrefix("_"), protocolName.lowercased().contains(needle) { protocols.append(protocolName) }
        }
        free(UnsafeMutableRawPointer(list))
    }
    guard !classes.isEmpty || !protocols.isEmpty else {
        return "No class or protocol matches \(name). If it's in a framework the app hasn't loaded, pass framework."
    }
    let limit = 60
    var lines: [String] = ["No exact match for \(name). Matching names (look one up for its members):"]
    if !classes.isEmpty {
        lines.append("Classes: " + classes.sorted().prefix(limit).joined(separator: ", ") + (classes.count > limit ? ", …" : ""))
    }
    if !protocols.isEmpty {
        lines.append("Protocols: " + protocols.sorted().prefix(limit).joined(separator: ", ") + (protocols.count > limit ? ", …" : ""))
    }
    return lines.joined(separator: "\n")
}

private func describeClass(_ cls: AnyClass) -> String {
    let name = NSStringFromClass(cls)
    var header = "class \(name)"
    if let superclass = class_getSuperclass(cls) { header += " : \(NSStringFromClass(superclass))" }
    var lines = [header]
    if let protocols = protocolNames(of: cls), !protocols.isEmpty {
        lines.append("Conforms to: " + protocols.joined(separator: ", "))
    }
    let metaclass: AnyClass? = object_getClass(cls)
    let classProperties = metaclass.map(propertyLines) ?? []
    let instanceProperties = propertyLines(cls)
    let propertyNames = Set((classProperties + instanceProperties).map { $0.split(separator: " ").first.map(String.init) ?? $0 })
    let classMethods = metaclass.map { methodNames($0, excluding: propertyNames) } ?? []
    let instanceMethods = methodNames(cls, excluding: propertyNames)

    if !classProperties.isEmpty { lines.append("\nClass properties (\(name).x):\n" + classProperties.joined(separator: "\n")) }
    if !classMethods.isEmpty { lines.append("\nClass methods (\(name).x(...)):\n" + classMethods.joined(separator: "\n")) }
    if !instanceProperties.isEmpty { lines.append("\nProperties:\n" + instanceProperties.joined(separator: "\n")) }
    if !instanceMethods.isEmpty { lines.append("\nMethods:\n" + instanceMethods.joined(separator: "\n")) }
    lines.append("\nCreate one with \(name).new() or \(name).alloc().initWith…(...). Members inherited from \(class_getSuperclass(cls).map(NSStringFromClass) ?? "the superclass") aren't listed; look it up for those.")
    return lines.joined(separator: "\n")
}

private func describeProtocol(_ proto: Protocol, name: String) -> String {
    var lines = ["protocol \(name)", "Implement it with NSObject.extend({ method(...) {} }, { protocols: [\(name)] }), using these names:"]
    for (required, label) in [(true, "Required"), (false, "Optional")] {
        var count: UInt32 = 0
        guard let list = protocol_copyMethodDescriptionList(proto, required, true, &count), count > 0 else { continue }
        let names = (0 ..< Int(count)).compactMap { index in list[index].name.map { "  \(nativeScriptName(selector: NSStringFromSelector($0)))" } }
        free(list)
        lines.append("\(label) methods:\n" + names.sorted().joined(separator: "\n"))
    }
    return lines.joined(separator: "\n")
}

private func protocolNames(of cls: AnyClass) -> [String]? {
    var count: UInt32 = 0
    guard let list = class_copyProtocolList(cls, &count) else { return nil }
    defer { free(UnsafeMutableRawPointer(list)) }
    return (0 ..< Int(count)).map { NSStringFromProtocol(list[$0]) }.filter { !$0.hasPrefix("_") }.sorted()
}

/// `name (readonly)` lines for the public-looking properties declared on `cls` itself.
private func propertyLines(_ cls: AnyClass) -> [String] {
    var count: UInt32 = 0
    guard let list = class_copyPropertyList(cls, &count) else { return [] }
    defer { free(list) }
    var lines: Set<String> = []
    for index in 0 ..< Int(count) {
        let property = list[index]
        let name = String(cString: property_getName(property))
        // Underscores mark private API and other frameworks' category additions (mf_isPadIdiom).
        guard !name.contains("_") else { continue }
        let readonly = property_copyAttributeValue(property, "R").map { free($0); return true } ?? false
        lines.insert(readonly ? "  \(name) (readonly)" : "  \(name)")
    }
    return lines.sorted()
}

/// JavaScript names of the methods declared on `cls` itself, without property accessors and private methods.
private func methodNames(_ cls: AnyClass, excluding properties: Set<String>) -> [String] {
    var count: UInt32 = 0
    guard let list = class_copyMethodList(cls, &count) else { return [] }
    defer { free(list) }
    var names: Set<String> = []
    for index in 0 ..< Int(count) {
        let selector = NSStringFromSelector(method_getName(list[index]))
        guard !selector.hasPrefix("_"), !selector.hasPrefix("."), !selector.contains("_") else { continue }
        let jsName = nativeScriptName(selector: selector)
        // Accessors read as the property: `name` and `setName:`.
        if properties.contains(jsName) { continue }
        if selector.hasPrefix("set"), selector.hasSuffix(":"), selector.filter({ $0 == ":" }).count == 1 {
            let property = selector.dropFirst(3).dropLast()
            let lowered = property.prefix(1).lowercased() + property.dropFirst()
            if properties.contains(lowered) { continue }
        }
        names.insert("  \(jsName)")
    }
    return names.sorted()
}
