import Foundation
@testable import StupidAgentCore
import Testing

struct CredentialSyncTests {
    private func defaults() throws -> UserDefaults { try #require(UserDefaults(suiteName: "sync-\(UUID().uuidString)")) }

    /// Two devices: settings of their own, the same synced servers.
    private func devices() throws -> (SettingsStore, SettingsStore) {
        let servers = Keychain(service: "servers", inDefaults: try defaults())
        func device() throws -> SettingsStore {
            SettingsStore(defaults: try defaults(), keychain: Keychain(service: "unused"), secretsInDefaults: true, servers: servers)
        }
        return (try device(), try device())
    }

    @Test func serversReachTheOtherDevice() throws {
        let (phone, mac) = try devices()
        let groq = ServerAccount(id: "a", preset: .groq)
        try phone.save(ModelSettings(account: groq.account, servers: [groq], modelId: "llama"))
        _ = try phone.refreshServers()
        var onMac = try mac.refreshServers()
        #expect(onMac.servers == [groq])
        // The chosen model is each device's own.
        #expect(onMac.modelId == "")

        // Added on one while the other, not yet refreshed, saves something else: neither is lost.
        let ollama = ServerAccount(id: "b", preset: .ollama, baseURL: "http://pc:11434/v1")
        onMac.servers.append(ollama)
        try mac.save(onMac)
        var onPhone = phone.load()
        onPhone.saveMemories = false
        try phone.save(onPhone)
        #expect(try phone.refreshServers().servers == [groq, ollama])

        // Removed on the Mac: the phone drops it and the model chosen on it.
        onMac.servers.removeAll { $0.id == "a" }
        try mac.save(onMac)
        let after = try phone.refreshServers()
        #expect(after.servers == [ollama])
        #expect(after.modelId == "")
        #expect(phone.load() == after)
    }

    @Test func serversFromBeforeSyncingAreAdded() throws {
        let own = try defaults()
        let groq = ServerAccount(id: "a", preset: .groq)
        own.set(try JSONEncoder().encode(ModelSettings(account: groq.account, servers: [groq], modelId: "llama")), forKey: "modelSettings")
        let servers = Keychain(service: "servers", inDefaults: try defaults())
        let store = SettingsStore(defaults: own, keychain: Keychain(service: "unused"), secretsInDefaults: true, servers: servers)
        #expect(try store.refreshServers().modelId == "llama")
        #expect(try servers.items().keys.sorted() == ["a"])
    }

    @Test func itemsOnThisDeviceMoveToTheSyncedOnes() throws {
        let keychain = Keychain(service: "s", inDefaults: try defaults())
        try keychain.write("synced", account: "both")
        try keychain.onThisDevice.write("local", account: "both")
        try keychain.onThisDevice.write("local", account: "one")
        try keychain.adoptItemsOnThisDevice()
        #expect(try keychain.items() == ["both": "synced", "one": "local"])
        #expect(try keychain.onThisDevice.items().isEmpty)

        try keychain.onThisDevice.write("local", account: "both")
        try keychain.adoptItemsOnThisDevice(replacing: true)
        #expect(keychain.read(account: "both") == "local")
    }

    @Test func aKeyMadeElsewhereGivesWayToTheOneOnThisDevice() throws {
        let keychain = Keychain(service: "ssh", inDefaults: try defaults())
        let existing = try SSHIdentity.replace(keychain: keychain.onThisDevice)
        _ = try SSHIdentity.loadOrCreate(keychain: keychain)
        try SSHIdentity.syncKey(keychain: keychain)
        #expect(try SSHIdentity.loadOrCreate(keychain: keychain).publicKeyLine == existing.publicKeyLine)
    }

    @Test func refusedTokensAreIgnoredUntilNewerOnesArrive() throws {
        let (store, _) = try devices()
        let old = ChatGPTTokens(accessToken: "a", refreshToken: "r0", idToken: nil, expiresAt: Date(), clientID: "c", email: nil)
        try store.setChatGPTTokens(old)
        store.rejectChatGPTTokens(old)
        #expect(store.chatGPTTokens() == nil)
        var newer = old
        newer.refreshToken = "r1"
        try store.setChatGPTTokens(newer)
        #expect(store.chatGPTTokens()?.refreshToken == "r1")
    }

    @Test func secretsMoveOutOfTheirOneItem() throws {
        let keychain = Keychain(service: "secrets", inDefaults: try defaults())
        let old = try ["exa", "github"].map { try StoredSecret(name: $0, value: "old-value-\($0)", hosts: ["a.test"]) }
        try keychain.onThisDevice.write(String(decoding: try JSONEncoder().encode(old), as: UTF8.self), account: "secrets")
        let store = SecretStore(keychain: keychain)
        // Hidden from the first read on.
        #expect(try store.redact("x old-value-exa") == "x {{secret:exa}}")
        #expect(try keychain.onThisDevice.items().isEmpty)
        #expect(try store.all() == old)

        // Two devices each add one: both stay.
        let other = SecretStore(keychain: keychain)
        try other.save(StoredSecret(name: "one", value: "value-one", hosts: ["a.test"]))
        try store.save(StoredSecret(name: "two", value: "value-two", hosts: ["a.test"]))
        try store.delete(name: "exa")
        #expect(try other.all().map(\.name) == ["github", "one", "two"])
        #expect(throws: ShellError.self) { try store.capture(name: "one", value: "stolen-value", host: "b.test") }
    }

    @Test func connectionsKeepTheirSignIns() throws {
        let store = ConnectionStore(keychain: Keychain(service: "c", inDefaults: try defaults()))
        var pc = ProjectsConnection(base: try #require(URL(string: "https://pc.example.com")))
        let pi = ProjectsConnection(base: try #require(URL(string: "https://pi.example.com")))
        try store.save(SavedConnection(connection: pc, token: "synced"))
        try store.adopt([pc, pi], tokens: [pc.id: "old", pi.id: "pi"])
        #expect(try store.load().map(\.token) == ["synced", "pi"])

        pc.name = "PC"
        try store.update(pc)
        #expect(try store.load().first == SavedConnection(connection: pc, token: "synced"))

        // Removed on another device: hearing from the computer doesn't bring it back.
        try store.remove(id: pc.id)
        try store.update(pc)
        #expect(try store.load().map(\.connection) == [pi])
    }
}
