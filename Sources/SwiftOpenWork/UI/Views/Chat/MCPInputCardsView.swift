import SwiftUI
import SwiftOpenWorkEngine

/// Questions and model requests a connector is waiting on, shown above the composer.
public struct MCPInputCardsView: View {
    @ObservedObject private var broker = MCPInputBroker.shared

    /// Only this chat's cards (and cards from runs with no chat) are shown.
    private let sessionId: String?

    public init(sessionId: String? = nil) { self.sessionId = sessionId }

    public var body: some View {
        ForEach(broker.pending.filter { $0.sessionId == nil || sessionId == nil || $0.sessionId == sessionId }) { request in
            switch request.kind {
            case .elicit(let message, let fields):
                ElicitationCard(request: request, message: message, fields: fields)
            case .sample(let system, let messages, let maxTokens):
                SamplingCard(request: request, system: system, messages: messages, maxTokens: maxTokens)
            }
        }
    }
}

private struct ElicitationCard: View {
    let request: MCPInputRequest
    let message: String
    let fields: [MCPInput.Field]
    @State private var values: [String: String] = [:]
    @State private var flags: [String: Bool] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(request.server) asks").font(.system(size: 12, weight: .semibold))
            Text(message.isEmpty ? "Please provide some information." : message).font(.system(size: 12))
            ForEach(fields) { field in
                VStack(alignment: .leading, spacing: 2) {
                    Text(field.title + (field.required ? " *" : "") + (field.detail.map { " — \($0)" } ?? ""))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    if field.type == "boolean" {
                        Toggle("", isOn: Binding(get: { flags[field.key] ?? (field.defaultValue == "true") }, set: { flags[field.key] = $0 }))
                            .labelsHidden()
                    } else if !field.options.isEmpty {
                        Picker("", selection: Binding(get: { values[field.key] ?? field.defaultValue ?? "" }, set: { values[field.key] = $0 })) {
                            Text("—").tag("")
                            ForEach(field.options, id: \.self) { Text($0).tag($0) }
                        }.labelsHidden()
                    } else {
                        TextField("", text: Binding(get: { values[field.key] ?? field.defaultValue ?? "" }, set: { values[field.key] = $0 }))
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }
            HStack {
                Button("Submit") {
                    var content: [String: Any] = [:]
                    for field in fields {
                        if field.type == "boolean" { content[field.key] = flags[field.key] ?? (field.defaultValue == "true") }
                        else { content[field.key] = values[field.key] ?? field.defaultValue ?? "" }
                    }
                    MCPInputBroker.shared.resolveElicitation(id: request.id, action: "accept", content: content)
                }.buttonStyle(.borderedProminent).controlSize(.small)
                Button("Decline") { MCPInputBroker.shared.resolveElicitation(id: request.id, action: "decline") }
                    .buttonStyle(.bordered).controlSize(.small)
            }
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 14)
    }
}

private struct SamplingCard: View {
    let request: MCPInputRequest
    let system: String
    let messages: [String]
    let maxTokens: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(request.server) wants to use your model").font(.system(size: 12, weight: .semibold))
            Text("Up to \(maxTokens) tokens. It would send:").font(.system(size: 11)).foregroundStyle(.secondary)
            ScrollView {
                Text(([system.isEmpty ? nil : "system: \(system)"].compactMap { $0 } + messages).joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 120)
            HStack {
                Button("Allow once") { MCPInputBroker.shared.resolveSample(id: request.id, allowed: true) }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                Button("Deny") { MCPInputBroker.shared.resolveSample(id: request.id, allowed: false) }
                    .buttonStyle(.bordered).controlSize(.small)
            }
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 14)
    }
}
