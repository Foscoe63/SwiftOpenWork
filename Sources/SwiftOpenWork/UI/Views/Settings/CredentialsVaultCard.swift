import SwiftUI
import SwiftOpenWorkEngine

/// Saved credentials: names only, never values. A connector refers to one as `${secret:NAME}` in a header or
/// environment value; the agent's shell commands see `$NAME`.
struct CredentialsVaultCard: View {
    @State private var names = AgentSecrets.names()
    @State private var newName = ""
    @State private var newValue = ""
    @State private var message = ""

    var body: some View {
        SettingsCard(
            title: "Credentials (\(names.count))",
            description: "Save a token once, then write ${secret:NAME} in a connector's headers or environment. Values stay in the Keychain and are never shown again.",
            icon: "key.fill"
        ) {
            VStack(alignment: .leading, spacing: 8) {
                if names.isEmpty { Text("No saved credentials.").font(.system(size: 11)).foregroundColor(.secondary) }
                ForEach(names, id: \.self) { name in
                    HStack {
                        Text(name).font(.system(size: 12, weight: .semibold, design: .monospaced))
                        Text("${secret:\(name)}").font(.system(size: 10.5, design: .monospaced)).foregroundColor(.secondary)
                        Spacer()
                        Button("Remove") { AgentSecrets.remove(name: name); names = AgentSecrets.names() }
                    }
                }
                HStack {
                    TextField("NAME (e.g. GITHUB_TOKEN)", text: $newName).textFieldStyle(.roundedBorder)
                    SecureField("Value", text: $newValue).textFieldStyle(.roundedBorder)
                    Button("Save") {
                        let name = newName.trimmingCharacters(in: .whitespaces).uppercased()
                        if !AgentSecrets.isValidName(name) { message = "Use upper-case letters, digits and underscores, starting with a letter." }
                        else if newValue.isEmpty { message = "Enter a value." }
                        else if AgentSecrets.save(name: name, value: newValue) { newName = ""; newValue = ""; message = "Saved"; names = AgentSecrets.names() }
                        else { message = "Could not save." }
                    }
                }
                if !message.isEmpty { Text(message).font(.system(size: 10.5)).foregroundColor(.secondary) }
            }
        }
    }
}
