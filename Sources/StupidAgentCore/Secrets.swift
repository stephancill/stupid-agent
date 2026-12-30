import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PiAI

/// A credential the agent can use without seeing it: a session key a sign-in returned, or an API key the user added in
/// Settings → Secrets. The agent writes `{{secret:name}}` where the value belongs, and the app puts the value in as
/// the request leaves, only for the hosts the secret is for.
public struct StoredSecret: Codable, Hashable, Sendable, Identifiable {
    public var name: String
    public var value: String
    /// The hosts the value may be sent to: exact names, lowercase.
    public var hosts: [String]

    public var id: String { name }
    public var reference: String { SecretReference.text(name) }

    /// Shorter values would turn up in ordinary output by chance, so they couldn't be hidden from it.
    public static let minimumLength = 8

    public init(name: String, value: String, hosts: [String]) throws {
        guard name.range(of: "^[a-z][a-z0-9_-]{0,63}$", options: .regularExpression) != nil else {
            throw ShellError("Secret names are lowercase letters, digits, - and _, starting with a letter.")
        }
        // A copied key often brings a line break, which no header can carry.
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count >= Self.minimumLength else {
            throw ShellError("A secret needs at least \(Self.minimumLength) characters, or it couldn't be hidden in output.")
        }
        let hosts = try hosts.map(Self.host)
        guard !hosts.isEmpty else { throw ShellError("Say which host the secret is for.") }
        self.name = name
        self.value = value
        self.hosts = Array(Set(hosts)).sorted()
    }

    /// The host in what the user typed: `api.example.com`, or a URL on it.
    static func host(_ text: String) throws -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.contains("*"), let host = URL(string: text.contains("://") ? text : "https://" + text)?.host, !host.isEmpty else {
            throw ShellError("\(text.isEmpty ? "An empty name" : text) isn't a host. Write it like api.example.com.")
        }
        return host
    }
}

/// `{{secret:name}}` in text.
enum SecretReference {
    // Anything between the braces, so a misspelt name fails instead of being sent as it is.
    private static let pattern = #"\{\{secret:([^{}]*)\}\}"#

    static func text(_ name: String) -> String { "{{secret:\(name)}}" }

    static func names(in text: String) -> [String] {
        replace(in: text) { _ in "" }.names
    }

    /// The text with each reference replaced. One pass: a value that looks like a reference stays as it is.
    static func replace(in text: String, _ value: (String) throws -> String) rethrows -> (text: String, names: [String]) {
        var result = ""
        var names: [String] = []
        var rest = text[...]
        while let match = rest.range(of: pattern, options: .regularExpression) {
            let name = String(rest[match].dropFirst("{{secret:".count).dropLast(2))
            result += rest[..<match.lowerBound]
            result += try value(name)
            names.append(name)
            rest = rest[match.upperBound...]
        }
        return (result + rest, names)
    }
}

/// The secrets, one synced Keychain item each by name, so changes on two devices don't overwrite each other. In the simulator, whose builds have no Keychain access, they're
/// in user defaults (see "Settings" in docs/IMPLEMENTATION.md).
public struct SecretStore: Sendable {
    private let read: @Sendable () throws -> [StoredSecret]
    private let put: @Sendable (StoredSecret) throws -> Void
    private let remove: @Sendable (String) throws -> Void
    /// Saving reads the item first, and commands of several chats run at once.
    private static let lock = NSLock()

    public init(read: @escaping @Sendable () throws -> String?, write: @escaping @Sendable (String) throws -> Void) {
        let load: @Sendable () throws -> [StoredSecret] = {
            guard let json = try read() else { return [] }
            return try JSONDecoder().decode([StoredSecret].self, from: Data(json.utf8))
        }
        let save: @Sendable ([StoredSecret]) throws -> Void = { try write(String(decoding: try JSONEncoder().encode($0), as: UTF8.self)) }
        self.read = load
        put = { secret in try save(try load().filter { $0.name != secret.name } + [secret]) }
        remove = { name in try save(try load().filter { $0.name != name }) }
    }

    public init(keychain: Keychain) {
        let put: @Sendable (StoredSecret) throws -> Void = { secret in
            try keychain.write(String(decoding: try JSONEncoder().encode(secret), as: UTF8.self), account: secret.name)
        }
        self.put = put
        remove = { try keychain.delete(account: $0) }
        read = {
            var secrets = try keychain.items().values.map { try JSONDecoder().decode(StoredSecret.self, from: Data($0.utf8)) }
            // Builds before syncing kept them all in one item on this device. Taken in on any read, so there's never a
            // time when they're missing from what's hidden in output; it goes once they're saved.
            let old = "secrets"
            if let json = try keychain.onThisDevice.items()[old] {
                for secret in try JSONDecoder().decode([StoredSecret].self, from: Data(json.utf8)) where !secrets.contains(where: { $0.name == secret.name }) {
                    try put(secret)
                    secrets.append(secret)
                }
                try keychain.onThisDevice.delete(account: old)
            }
            return secrets
        }
    }

    public static let standard: SecretStore = {
        if SettingsStore.isSimulator {
            let key = "simulator.secrets"
            return SecretStore(
                read: { UserDefaults.standard.string(forKey: key) },
                write: { UserDefaults.standard.set($0, forKey: key) })
        }
        return SecretStore(keychain: Keychain(service: "net.stupidtech.StupidAgent.secrets"))
    }()

    /// By name. Throws when the Keychain can't be read, rather than passing for empty: output would then go
    /// unchecked.
    public func all() throws -> [StoredSecret] {
        try Self.lock.withLock { try load() }
    }

    private func load() throws -> [StoredSecret] {
        try read().sorted { $0.name < $1.name }
    }

    /// Adds a secret, or replaces the one with its name. The user's own change; the agent's go through `capture`.
    public func save(_ secret: StoredSecret) throws {
        try Self.lock.withLock {
            // Fails when the others can't be read.
            _ = try load()
            try put(secret)
        }
    }

    public func delete(name: String) throws {
        try Self.lock.withLock {
            guard try load().contains(where: { $0.name == name }) else { throw ShellError("There's no secret named \(name).") }
            try remove(name)
        }
    }

    /// Saves a value `host` answered with. A new secret is for that host only. One that exists keeps its hosts, and only
    /// one of them can replace its value: another site can't put its own in place of it.
    func capture(name: String, value: String, host: String) throws {
        let new = try StoredSecret(name: name, value: value, hosts: [host])
        try Self.lock.withLock {
            guard var existing = try load().first(where: { $0.name == name }) else { return try put(new) }
            guard existing.hosts.contains(new.hosts[0]) else {
                throw ShellError("There's already a secret named \(name), for \(existing.hosts.joined(separator: ", ")). Save this one under another name.")
            }
            existing.value = new.value
            try put(existing)
        }
    }

    /// The secrets named, if all of them may go to `host`; nil for Linux on the iPhone, where any may be used.
    func secrets(named names: [String], for host: String?) throws -> [StoredSecret] {
        guard !names.isEmpty else { return [] }
        let all = try all()
        return try Set(names).sorted().map { name in
            guard let secret = all.first(where: { $0.name == name }) else {
                throw ShellError("There's no secret named \(name). `secret list` shows the ones there are; the user can add one in Settings → Secrets.")
            }
            if let host, !secret.hosts.contains(host.lowercased()) {
                throw ShellError("The secret \(name) is for \(secret.hosts.joined(separator: ", ")), not \(host). Only the user can add a host to it, in Settings → Secrets.")
            }
            return secret
        }
    }

    /// Output with every secret's value replaced by its reference, so one a server or command prints back isn't shown.
    func redact(_ data: Data) throws -> Data {
        // Longest first, since one value can contain another.
        let values = try all().flatMap { secret -> [(String, String)] in
            let json = SecretEncoding.json.encode(secret.value)
            // Some servers also escape the slashes in JSON.
            return Set([secret.value, SecretEncoding.url.encode(secret.value), json, json.replacingOccurrences(of: "/", with: "\\/")])
                .map { ($0, secret.reference) }
        }.sorted { $0.0.utf8.count > $1.0.utf8.count }
        var data = data
        for (value, reference) in values {
            let value = Data(value.utf8)
            guard data.range(of: value) != nil else { continue }
            var result = Data()
            var start = data.startIndex
            while let match = data.range(of: value, in: start ..< data.endIndex) {
                result.append(data[start ..< match.lowerBound])
                result.append(Data(reference.utf8))
                start = match.upperBound
            }
            result.append(data[start...])
            data = result
        }
        return data
    }

    func redact(_ text: String) throws -> String {
        String(decoding: try redact(Data(text.utf8)), as: UTF8.self)
    }

    /// Redacts a downloaded file in place, mapped rather than read, and rewritten only when it has a secret in it.
    func redact(file url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let redacted = try redact(data)
        if redacted != data { try redacted.write(to: url, options: .atomic) }
    }
}

/// How a value is written where it's put.
enum SecretEncoding {
    case plain, url, json

    func encode(_ value: String) -> String {
        switch self {
        case .plain: return value
        case .url: return value.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? value
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            guard let quoted = try? encoder.encode([value]) else { return value }
            return String(String(decoding: quoted, as: UTF8.self).dropFirst(2).dropLast(2))
        }
    }
}

/// The secrets one request or command uses, checked against where it goes.
struct SecretUse: Sendable {
    let secrets: [StoredSecret]

    static let none = SecretUse(secrets: [])

    /// For a request to `url`, whose own references aren't filled in yet. `texts` is everything that may have some.
    init(_ texts: [String], url raw: String, program: String, store: SecretStore?) throws {
        let names = (texts + [raw]).flatMap(SecretReference.names)
        guard !names.isEmpty else { self = .none; return }
        // The value mustn't be able to choose where it's sent.
        let rest = raw.range(of: "://").map { raw[$0.upperBound...] } ?? raw[...]
        guard SecretReference.names(in: String(rest.prefix { !"/?#".contains($0) })).isEmpty else {
            throw ShellError("\(program): a secret can't be part of the URL's host.")
        }
        let url = try BuiltinPrograms.url(from: SecretReference.replace(in: raw) { _ in "x" }.text, program: program)
        guard url.scheme?.lowercased() == "https" else { throw ShellError("\(program): secrets are only sent over https.") }
        self = try SecretUse(names: names, host: url.host ?? "", store: store)
    }

    init(names: [String], host: String?, store: SecretStore?) throws {
        guard !names.isEmpty else { self = .none; return }
        guard let store else { throw ShellError("Secrets aren't available here.") }
        secrets = try store.secrets(named: names, for: host)
    }

    private init(secrets: [StoredSecret]) {
        self.secrets = secrets
    }

    /// For text a shell reads, which sees the value inside quotes or not: only values that mean nothing to it may go in.
    func requireShellSafe(for place: String) throws {
        for secret in secrets where secret.value.range(of: "^[A-Za-z0-9_./+=:@%,-]+$", options: .regularExpression) == nil {
            throw ShellError("The secret \(secret.name) has characters a shell would interpret, so it can't go in \(place).")
        }
    }

    func fill(_ text: String, as encoding: SecretEncoding = .plain) -> String {
        guard !secrets.isEmpty else { return text }
        return SecretReference.replace(in: text) { name in
            // `init` found every name, so this is only a reference it wasn't given: left as it is.
            secrets.first { $0.name == name }.map { encoding.encode($0.value) } ?? SecretReference.text(name)
        }.text
    }

    /// A header's value. A line break in it would start another header.
    func header(_ text: String) throws -> String {
        let filled = fill(text)
        guard secrets.isEmpty || !filled.contains(where: \.isNewline) else { throw ShellError("A secret with several lines can't go in a header.") }
        return filled
    }

    /// Whether a redirect may be followed with the request's secrets still in it.
    func mayGo(to url: URL?) -> Bool {
        guard !secrets.isEmpty else { return true }
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return secrets.allSatisfy { $0.hosts.contains(host) }
    }
}

/// Stops a redirect that would take a request's secrets to a host they aren't for; the redirect itself is then the
/// response.
final class SecretRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    private let use: SecretUse

    init(_ use: SecretUse) {
        self.use = use
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(use.mayGo(to: request.url) ? request : nil)
    }
}

/// `name=field`: a field of a JSON response to save as a secret instead of showing it.
struct SecretCapture: Equatable, Sendable {
    var name: String
    /// The path to the value, such as `access_token` or `data.token`.
    var path: [String]

    init(parsing text: String) throws {
        let parts = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            throw ShellError("Write what to save as name=field, such as example=access_token for that field of the JSON response.")
        }
        name = parts[0]
        path = parts[1].split(separator: ".").map(String.init)
    }

    /// Saves the captured fields of a response and returns it with references in their place, and what happened in a
    /// line. A successful response without the field isn't shown: the value may be under a name nobody expected.
    static func apply(_ captures: [SecretCapture], to body: Data, response: HTTPURLResponse, store: SecretStore?) throws -> (body: Data, notes: [String], complete: Bool) {
        guard !captures.isEmpty else { return (body, [], true) }
        guard let store else { throw ShellError("Secrets aren't available here.") }
        guard (200 ..< 300).contains(response.statusCode) else {
            return (body, captures.map { "The secret \($0.name) wasn't saved: HTTP \(response.statusCode)." }, false)
        }
        guard let url = response.url, url.scheme?.lowercased() == "https", let host = url.host else {
            throw ShellError("Secrets are only saved from https responses. The response isn't shown.")
        }
        guard var json = try? JSONDecoder().decode(JSONValue.self, from: body) else {
            throw ShellError("No secret was saved: the response (HTTP \(response.statusCode), \(body.count) bytes) isn't JSON. It isn't shown, since it may hold the value.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var notes: [String] = []
        for capture in captures {
            var value: JSONValue? = json
            for key in capture.path {
                value = value?.objectValue?[key] ?? Int(key).flatMap { index in
                    value?.arrayValue.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                }
            }
            guard let text = value?.stringValue, !text.isEmpty else {
                // What a sign-in still waiting answers with, for services that say so with HTTP 200.
                var shown: JSONObject = [:]
                if let error = json.objectValue?["error"] { shown["error"] = error }
                shown["hidden_fields"] = .array((json.objectValue ?? [:]).keys.filter { $0 != "error" }.sorted().map { .string($0) })
                notes.append("The secret \(capture.name) wasn't saved: the response has no text at \(capture.path.joined(separator: ".")). Its values are hidden, since one may be the secret.")
                return (try encoder.encode(JSONValue.object(shown)), notes, false)
            }
            try store.capture(name: capture.name, value: text, host: host)
            // In the decoded text: the raw body can spell the value with any JSON escapes.
            json = replacing(text, with: SecretReference.text(capture.name), in: json)
            notes.append("Saved the secret \(capture.name). Use it as \(SecretReference.text(capture.name)).")
        }
        return (try encoder.encode(json), notes, true)
    }

    private static func replacing(_ value: String, with reference: String, in json: JSONValue) -> JSONValue {
        switch json {
        case let .string(text): .string(text.replacingOccurrences(of: value, with: reference))
        case let .array(items): .array(items.map { replacing(value, with: reference, in: $0) })
        case let .object(object): .object(object.mapValues { replacing(value, with: reference, in: $0) })
        default: json
        }
    }
}
