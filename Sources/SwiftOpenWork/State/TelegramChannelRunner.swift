import Foundation
import SwiftOpenWorkCore
import SwiftOpenWorkStorage
import SwiftOpenWorkEngine

/// Answers Telegram messages with an agent turn.
///
/// Each allowed chat continues its own conversation (a real session the user can open and audit);
/// `/new` starts a fresh one. A turn runs through `HeadlessAgentTurn`, so an action that needs
/// approval is refused and reported back rather than waiting on a dialog nobody is watching.
@MainActor
final class TelegramChannelRunner {
    static let shared = TelegramChannelRunner()
    static let tokenKey = "telegram.bot.token"

    private var task: Task<Void, Never>?
    private var sessionByChat: [Int64: String] = [:]
    private(set) var status = "Off"

    /// Start watching the settings. Safe to call more than once.
    func start(appState: AppState) {
        guard task == nil, !AppIdentity.isHostedByTests else { return }
        let startedAt = Date()
        task = Task { [weak self] in
            var offset = 0
            while !Task.isCancelled {
                guard let self else { return }
                let settings = appState.settings
                guard settings.telegramChannelEnabled,
                      let token = KeychainManager.shared.getSecret(forKey: Self.tokenKey), !token.isEmpty else {
                    self.status = settings.telegramChannelEnabled ? "No bot token" : "Off"
                    offset = 0
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    continue
                }
                let api = TelegramChannel.BotAPI(token: token)
                do {
                    let updates = try await api.updates(offset: offset, timeout: 25)
                    self.status = "Listening"
                    for update in updates {
                        offset = max(offset, update.update_id + 1)
                        await self.handle(update, api: api, appState: appState, startedAt: startedAt)
                    }
                } catch {
                    if Task.isCancelled { return }
                    self.status = "Error: \(error.localizedDescription)"
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                }
            }
        }
    }

    private func handle(_ update: TelegramChannel.Update, api: TelegramChannel.BotAPI, appState: AppState, startedAt: Date) async {
        let allowed = Set(appState.settings.telegramAllowedChatIds)
        switch TelegramChannel.decide(update, allowed: allowed, notBefore: startedAt) {
        case .ignore:
            return
        case .introduce(let chatId):
            try? await api.send(chatId: chatId, text: TelegramChannel.introduction(chatId: chatId))
        case .reset(let chatId):
            sessionByChat[chatId] = nil
            try? await api.send(chatId: chatId, text: "Started a new conversation.")
        case .run(let chatId, let text):
            let agentId = appState.settings.telegramAgentId
            let result = await HeadlessAgentTurn.run(
                prompt: text,
                title: "Telegram \(chatId)",
                appState: appState,
                agentId: agentId.isEmpty ? nil : agentId,
                continueSessionId: sessionByChat[chatId],
                onSessionStarted: { [weak self] id in self?.sessionByChat[chatId] = id }
            )
            let reply = result.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            for part in TelegramChannel.split(reply.isEmpty ? "The run produced no reply." : reply) {
                try? await api.send(chatId: chatId, text: part)
            }
        }
    }
}
