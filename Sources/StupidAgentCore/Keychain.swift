import Foundation
import Security

/// Generic passwords in the Keychain, available after first unlock. They sync to the user's other devices with iCloud
/// Keychain, unless `synced` is false: those stay on this device.
public struct Keychain: Sendable {
    public let service: String
    /// A Keychain access group shared with other targets, such as an App Group; nil is the app's own.
    public let accessGroup: String?
    public let synced: Bool
    /// Where the items are instead of the Keychain, for simulator builds and tests, which have no access to it.
    // `UserDefaults` is thread-safe; it isn't marked Sendable.
    nonisolated(unsafe) private let defaults: UserDefaults?

    public init(service: String, accessGroup: String? = nil, synced: Bool = true, inDefaults defaults: UserDefaults? = nil) {
        self.service = service
        self.accessGroup = accessGroup
        self.synced = synced
        self.defaults = defaults
    }

    public struct Failure: Error, LocalizedError {
        public let status: OSStatus
        public var errorDescription: String? { "Keychain error \(status)" }
    }

    /// The same items kept on this device only, as builds before syncing saved them.
    public var onThisDevice: Keychain { Keychain(service: service, accessGroup: accessGroup, synced: false, inDefaults: defaults) }

    private var serviceQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: synced,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        #if os(macOS)
        if Self.usesDataProtectionKeychain { query[kSecUseDataProtectionKeychain as String] = true }
        #endif
        return query
    }

    #if os(macOS)
    /// Whether this process reads the data protection Keychain, the one iCloud Keychain syncs with the iPhone: only
    /// programs signed with Keychain access groups can, such as the Mac host. Unsigned ones, such as `swift test`, read
    /// the login Keychain.
    static let usesDataProtectionKeychain: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) != nil
    }()
    #endif

    private func query(account: String) -> [String: Any] {
        var query = serviceQuery
        query[kSecAttrAccount as String] = account
        return query
    }

    private var defaultsPrefix: String { "keychain.\(synced ? "synced" : "local").\(service)." }

    public func read(account: String) -> String? {
        if let defaults { return defaults.string(forKey: defaultsPrefix + account) }
        var query = query(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Every item, by account. Throws when the Keychain can't be read, so that isn't taken for there being none.
    public func items() throws -> [String: String] {
        if let defaults {
            return defaults.dictionaryRepresentation().reduce(into: [:]) { items, entry in
                guard entry.key.hasPrefix(defaultsPrefix), let value = entry.value as? String else { return }
                items[String(entry.key.dropFirst(defaultsPrefix.count))] = value
            }
        }
        var query = serviceQuery
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status != errSecItemNotFound else { return [:] }
        guard status == errSecSuccess else { throw Failure(status: status) }
        return ((result as? [[String: Any]]) ?? []).reduce(into: [:]) { items, item in
            guard let account = item[kSecAttrAccount as String] as? String, let data = item[kSecValueData as String] as? Data else { return }
            items[account] = String(data: data, encoding: .utf8)
        }
    }

    public func write(_ value: String, account: String) throws {
        if let defaults { return defaults.set(value, forKey: defaultsPrefix + account) }
        let data = Data(value.utf8)
        let status = SecItemUpdate(query(account: account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(account: account)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = synced ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw Failure(status: added) }
        } else if status != errSecSuccess {
            throw Failure(status: status)
        }
    }

    /// Moves the items that earlier builds kept on this device to the synced ones. Where both have an account, the
    /// synced one stays unless `replacing`. Each is written before its old copy goes, so a failure loses nothing.
    public func adoptItemsOnThisDevice(replacing: Bool = false) throws {
        let local = onThisDevice
        let old = try local.items()
        guard !old.isEmpty else { return }
        let existing = try items()
        for (account, value) in old {
            if replacing || existing[account] == nil { try write(value, account: account) }
            try local.delete(account: account)
        }
    }

    /// Deletes the account's items in every access group except `keeping`, such as copies left in the app's own group.
    public func delete(account: String, exceptGroup keeping: String) throws {
        var search = query(account: account)
        search[kSecAttrAccessGroup as String] = nil
        search[kSecReturnAttributes as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: AnyObject?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        guard status != errSecItemNotFound else { return }
        guard status == errSecSuccess else { throw Failure(status: status) }
        let groups = ((result as? [[String: Any]]) ?? []).compactMap { $0[kSecAttrAccessGroup as String] as? String }
        for group in Set(groups) where group != keeping {
            try Keychain(service: service, accessGroup: group, synced: synced).delete(account: account)
        }
    }

    public func delete(account: String) throws {
        if let defaults { return defaults.removeObject(forKey: defaultsPrefix + account) }
        let status = SecItemDelete(query(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
