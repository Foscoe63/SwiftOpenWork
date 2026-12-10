import SwiftOpenWorkEngine
import SwiftUI

/// Engine, model and language for dictation, with the model download.
struct WhisperSettingsView: View {
    @AppStorage(WhisperPreferences.engineKey) private var engine = WhisperPreferences.apple
    @AppStorage(WhisperPreferences.modelKey) private var model = WhisperPreferences.defaultModel
    @AppStorage(WhisperPreferences.languageKey) private var language = ""
    private let models = WhisperModels.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Dictation engine", selection: $engine) {
                Text("Apple speech recognition").tag(WhisperPreferences.apple)
                Text("Whisper (on this Mac)").tag(WhisperPreferences.whisper)
            }

            if engine == WhisperPreferences.whisper {
                Picker("Model", selection: $model) {
                    ForEach(WhisperPreferences.models, id: \.id) { Text($0.label).tag($0.id) }
                }
                Picker("Language", selection: $language) {
                    ForEach(WhisperPreferences.languages, id: \.code) { Text($0.label).tag($0.code) }
                }
                HStack(spacing: 10) {
                    if models.busyModel != nil {
                        ProgressView(value: models.progress).frame(width: 160)
                        Text(models.progress < 1 ? "Downloading…" : "Preparing the model…")
                    } else if models.isInstalled(model) {
                        Label("Model downloaded", systemImage: "checkmark.circle.fill")
                        Button("Remove model") { models.remove(model) }
                    } else {
                        Button("Download model") { models.download(model) }
                        Text("Needed once, from Hugging Face.")
                    }
                }
                if let error = models.error {
                    Text(error).foregroundStyle(.red)
                }
                Text("Click the microphone to record, then click it again to get the text. Your audio stays on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
