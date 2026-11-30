import Foundation
import SwiftOpenWorkCore
import SwiftOpenWorkStorage

public final class ProviderRouter: Sendable {
    public static let shared = ProviderRouter()

    private init() {}

    public func client(for provider: ModelProvider) -> LLMProviderClient {
        switch provider.kind {
        case .omlx, .vmlx:
            return LocalInferenceRegistry.engine
        case .ollama:
            return OllamaService.shared
        case .anthropic:
            return AnthropicService.shared
        case .openai, .groq, .openrouter, .deepseek, .lmstudio, .llamacpp, .splash, .mistral, .gemini, .custom:
            return OpenAIService.shared
        }
    }

    /// Stream one reply. If the settings name fallback models and this provider fails before it has
    /// said anything, the next one is tried (see `ProviderFallback`). With none configured this is
    /// exactly `streamOnce`.
    public func stream(
        provider: ModelProvider,
        model: ModelInfo,
        systemPrompt: String,
        messages: [ChatMessage],
        temperature: Double,
        maxTokens: Int,
        reasoningEffort: ReasoningEffort,
        tools: [Tool] = [],
        onChunk: @Sendable @escaping (LLMStreamChunk) -> Void
    ) async throws {
        let settings = PersistenceManager.shared.loadSettings()
        let fallbacks = settings.providerFallbacks.isEmpty
            ? []
            : ProviderFallback.resolve(
                settings.providerFallbacks,
                providers: PersistenceManager.shared.loadProviders(),
                excluding: (provider, model)
            )
        guard !fallbacks.isEmpty else {
            try await streamOnce(
                provider: provider, model: model, systemPrompt: systemPrompt, messages: messages,
                temperature: temperature, maxTokens: maxTokens, reasoningEffort: reasoningEffort,
                tools: tools, onChunk: onChunk
            )
            return
        }
        try await ProviderFallback.run(
            targets: [ProviderFallback.Target(provider: provider, model: model)] + fallbacks,
            onChunk: onChunk
        ) { target, handler in
            try await streamOnce(
                provider: target.provider, model: target.model, systemPrompt: systemPrompt, messages: messages,
                temperature: temperature, maxTokens: maxTokens, reasoningEffort: reasoningEffort,
                tools: tools, onChunk: handler
            )
        }
    }

    func streamOnce(
        provider: ModelProvider,
        model: ModelInfo,
        systemPrompt rawSystemPrompt: String,
        messages: [ChatMessage],
        temperature: Double,
        maxTokens: Int,
        reasoningEffort: ReasoningEffort,
        tools: [Tool] = [],
        onChunk: @Sendable @escaping (LLMStreamChunk) -> Void
    ) async throws {
        var activeProvider = provider
        // Only Anthropic can cache a prefix, so only it sees the boundary.
        let systemPrompt = provider.kind == .anthropic ? rawSystemPrompt : PromptCache.flattened(rawSystemPrompt)

        // Built-in Apple Silicon / MLX: in-process engine, then optional local OpenAI-compatible
        // servers. Never silently replace failures with MockLLMService — that made every prompt
        // look identical ("offline fallback mode") regardless of the selected model.
        if provider.kind == .omlx || provider.kind == .vmlx {
            do {
                try await LocalInferenceRegistry.engine.streamChat(
                    provider: activeProvider,
                    model: model,
                    systemPrompt: systemPrompt,
                    messages: messages,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    reasoningEffort: reasoningEffort,
                    tools: tools,
                    onChunk: onChunk
                )
                return
            } catch {
                let detail = error.localizedDescription
                onChunk(LLMStreamChunk(
                    deltaText: """
                    \n\n⚠️ **Built-in MLX unavailable**

                    \(detail)

                    **What to do**
                    - Open **Local Models** and finish downloading a complete MLX model, or
                    - Switch the model picker to **Ollama**, **LM Studio**, or a **cloud** provider.
                    """,
                    isFinished: true
                ))
                throw error
            }
        }

        // Ollama uses its own HTTP API (`/api/chat`) and must keep its configured base URL.
        // Do NOT rewrite it through LocalMLXEngine (that appends `/v1` and breaks Ollama).
        if activeProvider.kind == .ollama {
            let selectedClient = OllamaService.shared
            do {
                try await selectedClient.streamChat(
                    provider: activeProvider,
                    model: model,
                    systemPrompt: systemPrompt,
                    messages: messages,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    reasoningEffort: reasoningEffort,
                    tools: tools,
                    onChunk: onChunk
                )
                return
            } catch {
                onChunk(LLMStreamChunk(
                    deltaText: "\n\n⚠️ **Ollama Error:** \(error.localizedDescription)\n\nIs Ollama running? Default URL: `\(activeProvider.baseUrl)`.",
                    isFinished: true
                ))
                throw error
            }
        }

        // Splash (github.com/incoai/splash) is a managed subprocess, not something the user starts
        // themselves: SwiftOpenWorkEngine.SplashServerManager owns launching, restarting on a model
        // change, and stopping it — the same "no terminal" experience as the built-in MLX engine.
        if activeProvider.kind == .splash {
            let settings = PersistenceManager.shared.loadSettings()
            let result = await SplashServerManager.shared.ensureRunning(modelId: model.id, baseUrl: activeProvider.baseUrl, settings: settings)
            if !result.success {
                // Stop cancels this task while `ensureRunning` is still polling for Splash to come
                // up; that surfaces as an ordinary failure, not a `CancellationError`, so it has to
                // be recognized here rather than assumed to always mean a real Splash problem.
                if Task.isCancelled {
                    throw CancellationError()
                }
                onChunk(LLMStreamChunk(
                    deltaText: "\n\n⚠️ **Splash Error:** \(result.message)",
                    isFinished: true
                ))
                throw NSError(domain: "ProviderRouter", code: 2, userInfo: [NSLocalizedDescriptionKey: result.message])
            }
            let selectedClient = client(for: activeProvider)
            do {
                try await selectedClient.streamChat(
                    provider: activeProvider,
                    model: model,
                    systemPrompt: systemPrompt,
                    messages: messages,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    reasoningEffort: reasoningEffort,
                    tools: tools,
                    onChunk: onChunk
                )
                return
            } catch {
                onChunk(LLMStreamChunk(
                    deltaText: "\n\n⚠️ **Splash Error:** \(error.localizedDescription)",
                    isFinished: true
                ))
                throw error
            }
        }

        // Other local OpenAI-compatible backends. LM Studio and llama.cpp each have their own
        // configured endpoint, so they go straight to it: the launcher below probes port 8000 first
        // and would rewrite the URL to whichever server answers.
        // Any other local provider is also left alone when its configured endpoint already answers,
        // so a custom host or port set in provider settings is honored; the launcher is the fallback.
        var usesConfiguredEndpoint = [ProviderKind.lmstudio, .llamacpp].contains(activeProvider.kind)
        if activeProvider.type == .local && !usesConfiguredEndpoint {
            usesConfiguredEndpoint = await Self.endpointResponds(activeProvider.baseUrl)
        }
        if activeProvider.type == .local && !usesConfiguredEndpoint {
            let res = await LocalInferenceRegistry.serverLauncher?.ensureServerRunning(modelId: model.id, settings: nil)
                ?? (success: false, message: "No local server launcher is registered in this build.", activePort: 0)
            if !res.success {
                let msg = res.message.isEmpty ? "Local backend failed to start." : res.message
                onChunk(LLMStreamChunk(
                    deltaText: "\n\n⚠️ **Local Model Error:** \(msg)",
                    isFinished: true
                ))
                throw NSError(
                    domain: "ProviderRouter",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: msg]
                )
            }
            // Only rewrite base URL for OpenAI-compatible local servers — never for Ollama.
            if res.activePort != 11434 {
                activeProvider.baseUrl = "http://127.0.0.1:\(res.activePort)/v1"
            }

            let selectedClient = client(for: activeProvider)
            do {
                try await selectedClient.streamChat(
                    provider: activeProvider,
                    model: model,
                    systemPrompt: systemPrompt,
                    messages: messages,
                    temperature: temperature,
                    maxTokens: maxTokens,
                    reasoningEffort: reasoningEffort,
                    tools: tools,
                    onChunk: onChunk
                )
                return
            } catch {
                onChunk(LLMStreamChunk(
                    deltaText: "\n\n⚠️ **Local Model Error:** \(error.localizedDescription)",
                    isFinished: true
                ))
                throw error
            }
        }

        // Remote / Cloud Providers (OpenAI, Anthropic, Groq, etc.)
        let selectedClient = client(for: activeProvider)
        do {
            try await selectedClient.streamChat(
                provider: activeProvider,
                model: model,
                systemPrompt: systemPrompt,
                messages: messages,
                temperature: temperature,
                maxTokens: maxTokens,
                reasoningEffort: reasoningEffort,
                tools: tools,
                onChunk: onChunk
            )
        } catch {
            onChunk(LLMStreamChunk(
                deltaText: "\n\n⚠️ **Provider Error (\(activeProvider.name)):**\n`\(error.localizedDescription)`\n\nPlease check your API key and network connection in Settings > Providers.",
                isFinished: true
            ))
            throw error
        }
    }

    /// True when something accepts connections at the URL's host and port. Any HTTP status counts:
    /// this asks "is a server there", not "is it healthy".
    static func endpointResponds(_ baseUrl: String) async -> Bool {
        guard var parts = URLComponents(string: baseUrl), parts.host != nil else { return false }
        parts.path = "/"
        parts.query = nil
        guard let url = parts.url else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.0
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return false }
        return resp is HTTPURLResponse
    }
}
