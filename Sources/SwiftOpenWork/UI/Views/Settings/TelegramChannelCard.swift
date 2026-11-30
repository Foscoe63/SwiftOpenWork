import SwiftUI
import SwiftOpenWorkCore
import SwiftOpenWorkStorage

/// Talk to an agent from Telegram.
struct TelegramChannelCard: View {
    @ObservedObject var appState: AppState
    @State private var token = ""
    @State private var hasToken = false
    @State private var chatIds = ""

    var body: some View {
        SettingsCard(
            title: "Telegram",
            description: "Message an agent from your phone. The bot polls Telegram, so nothing listens on this Mac. Only the private chats you list are answered, and anything that needs your approval is refused and reported back instead of waiting.",
            icon: "paperplane.fill",
            collapseKey: "advanced.telegram"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                SettingsRow(title: "Answer Telegram messages", subtitle: "Off by default. Status: \(TelegramChannelRunner.shared.status)", icon: "power") {
                    Toggle("", isOn: $appState.settings.telegramChannelEnabled).toggleStyle(.switch)
                }
                SettingsRow(title: "Bot token", subtitle: hasToken ? "Saved in the Keychain" : "From @BotFather. Saved in the Keychain, never in the settings file", icon: "key") {
                    HStack {
                        SecureField(hasToken ? "••••••••" : "123456:ABC…", text: $token)
                            .textFieldStyle(.roundedBorder).frame(width: 200)
                        Button("Save") {
                            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            _ = KeychainManager.shared.saveSecret(trimmed, forKey: TelegramChannelRunner.tokenKey)
                            token = ""
                            hasToken = true
                        }
                        if hasToken {
                            Button("Remove", role: .destructive) {
                                _ = KeychainManager.shared.deleteSecret(forKey: TelegramChannelRunner.tokenKey)
                                hasToken = false
                            }
                        }
                    }
                }
                SettingsRow(title: "Allowed chat ids", subtitle: "Comma-separated. Send /start to the bot from a chat and it replies with that chat's id", icon: "person.crop.circle.badge.checkmark") {
                    TextField("123456789, 987654321", text: $chatIds)
                        .textFieldStyle(.roundedBorder).frame(width: 220)
                        .onSubmit(commitChatIds)
                }
                SettingsRow(title: "Agent", subtitle: "Which agent answers", icon: "person.fill") {
                    Picker("", selection: $appState.settings.telegramAgentId) {
                        Text("Current agent").tag("")
                        ForEach(appState.agents) { agent in Text(agent.name).tag(agent.id) }
                    }
                    .labelsHidden().frame(maxWidth: 220)
                }
            }
        }
        .onAppear {
            hasToken = KeychainManager.shared.getSecret(forKey: TelegramChannelRunner.tokenKey) != nil
            chatIds = appState.settings.telegramAllowedChatIds.map(String.init).joined(separator: ", ")
        }
        .onDisappear(perform: commitChatIds)
    }

    private func commitChatIds() {
        appState.settings.telegramAllowedChatIds = chatIds
            .split(whereSeparator: { $0 == "," || $0 == " " })
            .compactMap { Int64($0) }
    }
}
