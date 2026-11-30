import SwiftUI
import SwiftOpenWorkCore

/// Models to switch to, in order, when the chosen one's provider is down, rate limited or out of
/// credit before it has said anything.
struct FallbackModelsCard: View {
    @ObservedObject var appState: AppState

    private var choices: [ProviderFallbackTarget] {
        appState.providers.filter(\.isEnabled).flatMap { provider in
            provider.models.map { ProviderFallbackTarget(providerId: provider.id, modelId: $0.id) }
        }
    }

    private func label(_ target: ProviderFallbackTarget) -> String {
        guard let provider = appState.providers.first(where: { $0.id == target.providerId }) else { return "Removed provider" }
        let model = provider.models.first(where: { $0.id == target.modelId })?.name ?? target.modelId
        return "\(provider.name) · \(model)"
    }

    var body: some View {
        SettingsCard(
            title: "Fallback Models",
            description: "If the chosen model's provider fails before answering (outage, rate limit, no credit), try these in order. Once a reply has started it is never switched.",
            icon: "arrow.triangle.branch",
            collapseKey: "aiProviders.fallbacks"
        ) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(appState.settings.providerFallbacks.enumerated()), id: \.element.id) { index, target in
                    HStack {
                        Text("\(index + 1).").foregroundStyle(.secondary)
                        Text(label(target))
                        Spacer()
                        Button { move(index, by: -1) } label: { Image(systemName: "chevron.up") }
                            .disabled(index == 0)
                        Button { move(index, by: 1) } label: { Image(systemName: "chevron.down") }
                            .disabled(index == appState.settings.providerFallbacks.count - 1)
                        Button(role: .destructive) { appState.settings.providerFallbacks.remove(at: index) } label: {
                            Image(systemName: "trash")
                        }
                    }
                    .buttonStyle(.borderless)
                }
                Menu {
                    ForEach(choices.filter { !appState.settings.providerFallbacks.contains($0) }) { choice in
                        Button(label(choice)) { appState.settings.providerFallbacks.append(choice) }
                    }
                } label: {
                    Label("Add a fallback model", systemImage: "plus.circle.fill")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
    }

    private func move(_ index: Int, by offset: Int) {
        let target = index + offset
        guard appState.settings.providerFallbacks.indices.contains(target) else { return }
        appState.settings.providerFallbacks.swapAt(index, target)
    }
}
