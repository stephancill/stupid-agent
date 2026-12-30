import Foundation

/// A connection with its sign-in, as saved.
public struct SavedConnection: Codable, Hashable, Sendable {
    public var connection: ProjectsConnection
    public var token: String?

    public init(connection: ProjectsConnection, token: String?) {
        self.connection = connection
        self.token = token
    }
}

/// The connections and their sign-ins: one synced Keychain item each, by address, so changes made on two devices don't
/// overwrite each other.
public struct ConnectionStore: Sendable {
    private let keychain: Keychain

    public init(keychain: Keychain) {
        self.keychain = keychain
    }

    /// Every connection, by address.
    public func load() throws -> [SavedConnection] {
        try keychain.items().sorted { $0.key < $1.key }.map { try JSONDecoder().decode(SavedConnection.self, from: Data($0.value.utf8)) }
    }

    public func save(_ saved: SavedConnection) throws {
        try keychain.write(String(decoding: try JSONEncoder().encode(saved), as: UTF8.self), account: saved.connection.id)
    }

    /// Saves what a computer said about itself, with the sign-in saved now. Does nothing for a connection that another
    /// device removed.
    public func update(_ connection: ProjectsConnection) throws {
        guard let json = try keychain.items()[connection.id] else { return }
        var saved = try JSONDecoder().decode(SavedConnection.self, from: Data(json.utf8))
        guard saved.connection != connection else { return }
        saved.connection = connection
        try save(saved)
    }

    public func remove(id: String) throws {
        try keychain.delete(account: id)
    }

    /// Takes in connections saved by builds that didn't sync them; ones already here stay as they are, but get a
    /// sign-in if they have none.
    public func adopt(_ connections: [ProjectsConnection], tokens: [String: String]) throws {
        let existing = Dictionary(uniqueKeysWithValues: try load().map { ($0.connection.id, $0) })
        for connection in connections {
            var saved = existing[connection.id] ?? SavedConnection(connection: connection, token: nil)
            saved.token = saved.token ?? tokens[connection.id]
            if saved != existing[connection.id] { try save(saved) }
        }
    }
}
