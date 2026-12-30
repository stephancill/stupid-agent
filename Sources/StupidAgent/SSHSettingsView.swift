// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import SwiftUI

/// Settings → SSH: the app's public key to add to computers, a new key, and the computers it has connected to.
struct SSHSettingsView: View {
    @State private var identity: SSHIdentity?
    @State private var hosts: [KnownHosts.Entry] = []
    @State private var forgetting: KnownHosts.Entry?
    @State private var replacingKey = false
    @State private var copied = false
    @State private var error: String?

    private let knownHosts = KnownHosts.standard

    var body: some View {
        List {
            Section {
                if let identity {
                    Text(identity.publicKeyLine)
                        .font(.footnote)
                        .textSelection(.enabled)
                    Button(copied ? "Copied" : "Copy Public Key") {
                        UIPasteboard.general.string = identity.publicKeyLine
                        copied = true
                    }
                    ShareLink("Share Public Key", item: identity.publicKeyLine)
                }
            } header: {
                Text("App Key")
            } footer: {
                Text("The agent logs in to computers with this key. To let it in, add the key as a line in ~/.ssh/authorized_keys on the computer. The key is stored in iCloud Keychain, so your other devices use the same one.")
            }

            Section {
                if hosts.isEmpty {
                    Text("No computers yet. They're listed here after the agent first connects to them.").foregroundStyle(.secondary)
                }
                ForEach(hosts) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.host)
                        Text("\(entry.keyType) \(entry.fingerprint)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .onDelete { offsets in
                    forgetting = offsets.first.map { hosts[$0] }
                }
            } header: {
                Text("Known Computers")
            } footer: {
                Text("A computer's key is saved the first time the agent connects. If it changes later, the agent stops connecting until you forget the old key here.")
            }

            Section {
                Button("Make New Key", role: .destructive) { replacingKey = true }
            }
        }
        .navigationTitle("SSH")
        .onAppear(perform: reload)
        .alert(
            "Forget \(forgetting?.host ?? "Computer")?",
            isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Forget", role: .destructive) {
                if let forgetting { perform { try knownHosts.remove(forgetting) } }
            }
        } message: {
            Text("The next connection trusts whatever key the computer presents.")
        }
        .alert("Make a New Key?", isPresented: $replacingKey) {
            Button("Cancel", role: .cancel) {}
            Button("Make New Key", role: .destructive) {
                perform {
                    try SSHIdentity.replace()
                    copied = false
                }
            }
        } message: {
            Text("Computers that have the current key stop accepting the agent, from all your devices, until you add the new one.")
        }
        .alert("Couldn't Change SSH", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func reload() {
        hosts = knownHosts.entries()
        do {
            identity = try SSHIdentity.loadOrCreate()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func perform(_ change: () throws -> Void) {
        do {
            try change()
        } catch {
            self.error = error.localizedDescription
        }
        reload()
    }
}
#endif
