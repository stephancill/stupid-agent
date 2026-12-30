import CryptoKit
import Foundation

/// The app's SSH key: one Ed25519 key, made on first use and kept in the Keychain, which syncs it to the user's
/// other devices. The user adds its public key to `~/.ssh/authorized_keys` on the computers the agent may reach.
public struct SSHIdentity: Sendable {
    public let privateKey: Curve25519.Signing.PrivateKey

    public static let keychain = Keychain(service: "net.stupidtech.StupidAgent.ssh")
    static let account = "id_ed25519"
    /// The comment at the end of the public key, which names the key in authorized_keys.
    public static let comment = "stupid-agent"

    public init(privateKey: Curve25519.Signing.PrivateKey) {
        self.privateKey = privateKey
    }

    /// The saved key, or a new one saved now. Throws when the Keychain refuses, rather than using a key that would be
    /// lost.
    public static func loadOrCreate(keychain: Keychain = keychain) throws -> SSHIdentity {
        if let saved = keychain.read(account: account) {
            guard let data = Data(base64Encoded: saved) else { throw ShellError("The saved SSH key is damaged. Make a new one in Settings → SSH.") }
            return SSHIdentity(privateKey: try Curve25519.Signing.PrivateKey(rawRepresentation: data))
        }
        return try replace(keychain: keychain)
    }

    /// Syncs the key that earlier builds kept on this device only. It replaces a synced one, which a device without a
    /// key may have made: this one is on the computers the user added it to.
    public static func syncKey(keychain: Keychain = keychain) throws {
        try keychain.adoptItemsOnThisDevice(replacing: true)
    }

    /// Makes and saves a new key: computers that had the old one's public key no longer accept the app.
    @discardableResult
    public static func replace(keychain: Keychain = keychain) throws -> SSHIdentity {
        let key = Curve25519.Signing.PrivateKey()
        try keychain.write(key.rawRepresentation.base64EncodedString(), account: account)
        return SSHIdentity(privateKey: key)
    }

    /// `ssh-ed25519 AAAA… stupid-agent`, the line for authorized_keys.
    public var publicKeyLine: String {
        Self.publicKeyLine(raw: privateKey.publicKey.rawRepresentation)
    }

    public static func publicKeyLine(raw: Data) -> String {
        "ssh-ed25519 \(blob(raw: raw).base64EncodedString()) \(comment)"
    }

    /// The SSH wire encoding of an Ed25519 public key: the type and the key, each length-prefixed.
    static func blob(raw: Data) -> Data {
        sshString(Data("ssh-ed25519".utf8)) + sshString(raw)
    }

    /// `SHA256:…`, as `ssh-keygen -l` shows a key.
    public var fingerprint: String {
        Self.fingerprint(blob: Self.blob(raw: privateKey.publicKey.rawRepresentation))
    }

    public static func fingerprint(blob: Data) -> String {
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }
}

func sshString(_ data: Data) -> Data {
    var length = UInt32(data.count).bigEndian
    return Data(bytes: &length, count: 4) + data
}

/// Host keys of the computers the agent connected to, in OpenSSH's known_hosts format. A new host is trusted on first
/// use and remembered; a host whose key changed is refused until the user forgets it in Settings → SSH.
public struct KnownHosts: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Application Support/ssh/known_hosts.
    public static var standard: KnownHosts {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return KnownHosts(url: base.appendingPathComponent("ssh/known_hosts"))
    }

    public struct Entry: Hashable, Sendable, Identifiable {
        /// `host` or `[host]:port`.
        public var host: String
        /// `ssh-ed25519 AAAA…`
        public var key: String
        public var id: String { host + " " + key }

        public init(host: String, key: String) {
            self.host = host
            self.key = key
        }

        /// The key's type, such as ssh-ed25519.
        public var keyType: String { key.split(separator: " ").first.map(String.init) ?? "" }

        public var fingerprint: String {
            let parts = key.split(separator: " ")
            guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return "" }
            return SSHIdentity.fingerprint(blob: blob)
        }
    }

    public enum Check: Equatable, Sendable {
        case known
        /// First seen now, and saved.
        case added
        /// Different from the saved key: possibly someone in the middle.
        case changed(saved: String)
    }

    private static let lock = NSLock()

    public func entries() -> [Entry] {
        Self.lock.withLock { read() }
    }

    private func read() -> [Entry] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, !line.hasPrefix("#") else { return nil }
            return Entry(host: String(parts[0]), key: String(parts[1]).trimmingCharacters(in: .whitespaces))
        }
    }

    private func write(_ entries: [Entry]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = entries.map { "\($0.host) \($0.key)\n" }.joined()
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    /// Compares a host's key with the saved one, saving it when the host is new.
    /// `key` is the OpenSSH form, `type base64`, without a comment.
    public func check(host: String, key: String) throws -> Check {
        try Self.lock.withLock {
            var all = read()
            let saved = all.filter { $0.host == host }
            if saved.contains(where: { $0.key == key }) { return .known }
            if let other = saved.first { return .changed(saved: other.key) }
            all.append(Entry(host: host, key: key))
            try write(all)
            return .added
        }
    }

    public func remove(_ entry: Entry) throws {
        try Self.lock.withLock {
            try write(read().filter { $0 != entry })
        }
    }
}
