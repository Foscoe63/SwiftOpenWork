import Foundation
import AppKit
import SwiftUI
import Combine
import SwiftOpenWorkCore
import SwiftOpenWorkStorage
import SwiftOpenWorkLocalInference
import SwiftOpenWorkEngine

@MainActor
extension AppState {
    // MARK: - Providers & Models
    public func saveProvider(_ provider: ModelProvider) {
        if let idx = providers.firstIndex(where: { $0.id == provider.id }) {
            providers[idx] = provider
        } else {
            providers.append(provider)
        }
        persistence.saveProviders(providers)
    }

    /// Fill in cloud API keys for the provider settings screens, which show them.
    ///
    /// Keys are not loaded at launch (see `ProviderCredentials`), so a key field would read as empty
    /// until the key was used. Called when those screens appear; reads run off the main thread, and
    /// nothing is saved — the keys are already in the Keychain.
    public func loadProviderKeysForDisplay() {
        let missing = providers.filter { $0.apiKey.isEmpty && $0.kind != .omlx && $0.kind != .vmlx }
        guard !missing.isEmpty else { return }
        Task { [weak self] in
            for provider in missing {
                let filled = await ProviderCredentials.hydrated(provider)
                guard !filled.apiKey.isEmpty else { continue }
                await MainActor.run {
                    guard let self, let index = self.providers.firstIndex(where: { $0.id == provider.id }),
                          self.providers[index].apiKey.isEmpty else { return }
                    self.providers[index].apiKey = filled.apiKey
                }
            }
        }
    }

    public func deleteProvider(_ provider: ModelProvider) {
        ProviderCredentials.forget(provider.id)
        providers.removeAll(where: { $0.id == provider.id })
        persistence.saveProviders(providers)
    }

    // MARK: - MLX Local Runtime & Discovery

    /// Re-apply the GPU memory budget ratio to the models already in memory.
    ///
    /// Moving that slider changes every "Runs well" / "Memory may be tight" badge, because the
    /// verdict is measured against `physicalRAM * ratio`. The alternative — a full rescan per
    /// slider step — walks every attached model volume, so re-judge what is already loaded
    /// instead. A rescan produces the same verdicts; see `scanInstalledModels`.
    public func rejudgeLocalMLXCompatibility() {
        let ratio = settings.mlxGpuMemoryBudgetRatio
        localMLXModels = localMLXModels.map { $0.judged(atBudgetRatio: ratio) }
    }

    public func rescanMLXModels() {
        isScanningMLX = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let models = LocalMLXEngine.shared.scanInstalledModels(settings: PersistenceManager.shared.loadSettings())
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.localMLXModels = models
                self.isScanningMLX = false

                // Synchronize discovered MLX models with the oMLX / vMLX providers
                let installed = models.filter { $0.isDownloaded }
                if !installed.isEmpty {
                    for i in 0..<self.providers.count {
                        if self.providers[i].kind == .omlx || self.providers[i].kind == .vmlx {
                            var updatedModels: [ModelInfo] = []
                            for m in installed {
                                let info = ModelInfo(
                                    id: m.id,
                                    name: "\(m.name) (\(m.quantization ?? "MLX"))",
                                    providerId: self.providers[i].id,
                                    contextWindow: m.contextWindow ?? 131072,
                                    supportsVision: m.isVLM,
                                    supportsReasoning: m.useCase == .reasoning,
                                    supportsStreaming: true,
                                    supportsTools: true,
                                    description: m.description,
                                    isDefault: m.isTopPick,
                                    speedTier: m.useCase == .fast ? "Fast" : "Powerful"
                                )
                                updatedModels.append(info)
                            }
                            if !updatedModels.isEmpty {
                                self.providers[i].models = updatedModels
                            }
                        }
                    }
                    self.persistence.saveProviders(self.providers)
                }
            }
        }
    }

    public func pullMLXModel(_ model: LocalMLXModel) {
        isPullingModel = true
        pullModelProgress = 0.0
        pullModelStatusText = "Downloading \(model.name) weights..."

        Task { [weak self] in
            guard let self = self else { return }
            do {
                try await LocalMLXEngine.shared.pullModel(repoId: model.id) { [weak self] fraction, status in
                    Task { @MainActor in
                        self?.pullModelProgress = fraction
                        self?.pullModelStatusText = "\(status)"
                    }
                }
                await MainActor.run {
                    self.isPullingModel = false
                    self.showToast("MLX model '\(model.name)' installed successfully!")
                    self.rescanMLXModels()
                }
            } catch {
                await MainActor.run {
                    self.isPullingModel = false
                    self.showToast("Download failed: \(error.localizedDescription)")
                }
            }
        }
    }

    public func pullOllamaModel(name: String) {
        guard let ollama = providers.first(where: { $0.kind == .ollama }) else { return }
        isPullingModel = true
        pullModelProgress = 0.0
        pullModelStatusText = "Connecting to Ollama at \(ollama.baseUrl)..."
        
        Task { [weak self] in
            guard let self = self else { return }
            do {
                try await OllamaService.shared.pullModel(provider: ollama, modelName: name) { [weak self] fraction, status in
                    Task { @MainActor in
                        self?.pullModelProgress = fraction
                        self?.pullModelStatusText = "\(status): \(Int(fraction * 100))%"
                    }
                }
                await MainActor.run {
                    self.isPullingModel = false
                    self.showToast("Model \(name) pulled successfully!")
                    self.refreshModels(for: ollama)
                }
            } catch {
                await MainActor.run {
                    self.isPullingModel = false
                    self.showToast("Failed to pull model: \(error.localizedDescription)")
                }
            }
        }
    }

    public func refreshModels(for provider: ModelProvider) {
        Task { [weak self] in
            do {
                let models = try await ProviderRouter.shared.client(for: provider).listModels(provider: provider)
                await MainActor.run {
                    guard let self else { return }
                    if let idx = self.providers.firstIndex(where: { $0.id == provider.id }) {
                        if !models.isEmpty {
                            self.providers[idx].models = models
                            self.persistence.saveProviders(self.providers)
                            self.showToast("Fetched \(models.count) models for \(provider.name)")
                        } else {
                            self.showToast("No models returned by \(provider.name) endpoint (\(provider.baseUrl))")
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self?.showToast("Could not fetch models: \(error.localizedDescription)")
                }
            }
        }
    }
}
