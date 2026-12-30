// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import StupidAgentCore
import StupidAgentLinux
import SwiftUI

/// Settings → Secrets: the credentials the agent can use without seeing them, saved by it from a sign-in or added
/// here. Tap one to change where it may be sent or replace it, swipe to delete it. Values are never shown.
struct SecretsView: View {
    @State private var secrets: [StoredSecret] = []
    @State private var editing: EditedSecret?
    @State private var deleting: StoredSecret?
    @State private var error: String?

    var body: some View {
        List {
            if !secrets.isEmpty {
                Section {
                    ForEach(secrets) { secret in
                        Button { editing = EditedSecret(existing: secret) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(secret.name).foregroundStyle(Color.primary)
                                Text(secret.hosts.joined(separator: ", "))
                                    .font(.subheadline)
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) { deleting = secret }
                        }
                    }
                } footer: {
                    Text("The agent uses these by name and doesn't see their values. Each is only sent to its hosts\(LinuxHost.isIncluded ? ", except by programs in Linux, which can send it anywhere" : ""). They're stored in iCloud Keychain and work on your other devices.")
                }
            }
        }
        .navigationTitle("Secrets")
        .toolbar {
            Button("Add Secret", systemImage: "plus") { editing = EditedSecret() }
        }
        .overlay {
            if secrets.isEmpty {
                ContentUnavailableView(
                    "No Secrets", systemImage: "key",
                    description: Text("Add an API key the agent can use without seeing it. Sign-ins it makes for you can be saved here too."))
            }
        }
        .onAppear(perform: reload)
        .sheet(item: $editing, onDismiss: reload) { SecretEditor(edited: $0) }
        .alert(
            "Delete \(deleting?.name ?? "")?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
        ) {
            Button("Delete", role: .destructive) {
                guard let secret = deleting else { return }
                do {
                    try SecretStore.standard.delete(name: secret.name)
                } catch {
                    self.error = error.localizedDescription
                }
                reload()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It's deleted from all your devices, and commands that use it stop working. The credential itself stays valid until you revoke it where it was made.")
        }
        .alert("Couldn't Change Secrets", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func reload() {
        do {
            secrets = try SecretStore.standard.all()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct EditedSecret: Identifiable {
    let id = UUID()
    var existing: StoredSecret?
}

/// Adds a secret, or changes one's hosts and value.
private struct SecretEditor: View {
    @Environment(\.dismiss) private var dismiss
    let edited: EditedSecret
    @State private var name: String
    @State private var value = ""
    @State private var hosts: String
    @State private var error: String?

    init(edited: EditedSecret) {
        self.edited = edited
        _name = State(initialValue: edited.existing?.name ?? "")
        _hosts = State(initialValue: edited.existing?.hosts.joined(separator: ", ") ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .disabled(edited.existing != nil)
                        .foregroundStyle(edited.existing == nil ? .primary : .secondary)
                    SecureField(edited.existing == nil ? "Value" : "New Value", text: $value)
                } footer: {
                    Text(edited.existing == nil ? "Name it in lowercase, such as github." : "Leave the value empty to keep the current one.")
                }
                Section {
                    TextField("api.example.com", text: $hosts)
                        .keyboardType(.URL)
                } header: {
                    Text("Hosts")
                } footer: {
                    Text("The only hosts it may be sent to, separated by commas.\(LinuxHost.isIncluded ? " Programs in Linux aren't limited to these." : "")")
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle(edited.existing == nil ? "Add Secret" : "Edit Secret")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(name.isEmpty || hosts.isEmpty || (edited.existing == nil && value.isEmpty))
                }
            }
            .alert("Couldn't Save", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
        }
    }

    private func save() {
        do {
            let hosts = hosts.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
            let secret = try StoredSecret(name: name, value: value.isEmpty ? edited.existing?.value ?? "" : value, hosts: hosts)
            if edited.existing == nil, try SecretStore.standard.all().contains(where: { $0.name == name }) {
                throw ShellError("There's already a secret named \(name).")
            }
            try SecretStore.standard.save(secret)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
#endif
