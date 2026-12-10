import AVFoundation
import Foundation
import Observation
@preconcurrency import WhisperKit

/// On-device Whisper dictation: the settings, the model download, the recording and the transcription.
/// Audio never leaves the Mac; only the model itself is downloaded, once, from Hugging Face.
public enum WhisperPreferences {
    public static let engineKey = "dictationEngine"
    public static let modelKey = "whisperModel"
    public static let languageKey = "whisperLanguage"

    public static let apple = "apple"
    public static let whisper = "whisper"

    public static let models: [(id: String, label: String)] = [
        ("openai_whisper-tiny", "Tiny (fastest, least accurate)"),
        ("openai_whisper-base", "Base (recommended to start)"),
        ("openai_whisper-small", "Small (more accurate)"),
        ("openai_whisper-large-v3-v20240930_626MB", "Large v3 Turbo (best, about 630 MB)"),
    ]
    public static let defaultModel = "openai_whisper-base"

    /// Empty means "detect the language".
    public static let languages: [(code: String, label: String)] = [
        ("", "Detect automatically"), ("en", "English"), ("es", "Spanish"), ("fr", "French"),
        ("de", "German"), ("it", "Italian"), ("pt", "Portuguese"), ("nl", "Dutch"),
        ("ja", "Japanese"), ("ko", "Korean"), ("zh", "Chinese"), ("hi", "Hindi"),
    ]

    public static var usesWhisper: Bool { UserDefaults.standard.string(forKey: engineKey) == whisper }
    public static var model: String { UserDefaults.standard.string(forKey: modelKey) ?? defaultModel }
    public static var language: String { UserDefaults.standard.string(forKey: languageKey) ?? "" }
}

/// Which models are on disk, and downloading or removing them.
@MainActor
@Observable
public final class WhisperModels {
    public static let shared = WhisperModels()

    /// The model being downloaded or prepared, if any.
    public private(set) var busyModel: String?
    public private(set) var progress: Double = 0
    public private(set) var error: String?
    /// Bumped when a model is added or removed, so views re-read `isInstalled`.
    private var revision = 0

    private static var base: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "WhisperDictation", isDirectory: true)
            .appendingPathComponent("Whisper", isDirectory: true)
    }

    private static func pathKey(_ model: String) -> String { "whisperFolder." + model }

    static var tokenizerBase: URL { base }

    public func folder(for model: String) -> URL? {
        _ = revision
        guard let path = UserDefaults.standard.string(forKey: Self.pathKey(model)),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    public func isInstalled(_ model: String) -> Bool { folder(for: model) != nil }

    public func download(_ model: String) {
        guard busyModel == nil else { return }
        busyModel = model
        progress = 0
        error = nil
        Task {
            do {
                try FileManager.default.createDirectory(at: Self.base, withIntermediateDirectories: true)
                let folder = try await WhisperKit.download(variant: model, downloadBase: Self.base) { update in
                    let fraction = update.fractionCompleted
                    Task { @MainActor in WhisperModels.shared.progress = fraction }
                }
                // Loading once fetches the tokenizer too, so later dictation works offline.
                try await WhisperTranscriber.shared.load(folder: folder)
                UserDefaults.standard.set(folder.path, forKey: Self.pathKey(model))
            } catch {
                self.error = "The Whisper model could not be downloaded: \(error.localizedDescription)"
            }
            busyModel = nil
            revision += 1
        }
    }

    public func remove(_ model: String) {
        if let folder = folder(for: model) { try? FileManager.default.removeItem(at: folder) }
        UserDefaults.standard.removeObject(forKey: Self.pathKey(model))
        revision += 1
        Task { await WhisperTranscriber.shared.unload() }
    }
}

/// Keeps one loaded model and runs it off the main thread.
actor WhisperTranscriber {
    static let shared = WhisperTranscriber()

    private var kit: WhisperKit?
    private var loaded: URL?

    func load(folder: URL) async throws {
        if loaded == folder, kit != nil { return }
        let config = WhisperKitConfig(
            modelFolder: folder.path,
            tokenizerFolder: await WhisperModels.tokenizerBase,
            verbose: false,
            load: true,
            download: false
        )
        kit = try await WhisperKit(config)
        loaded = folder
    }

    func unload() {
        kit = nil
        loaded = nil
    }

    func transcribe(file: URL, folder: URL, language: String) async throws -> String {
        try await load(folder: folder)
        guard let kit else { return "" }
        let options = DecodingOptions(
            language: language.isEmpty ? nil : language,
            detectLanguage: language.isEmpty,
            skipSpecialTokens: true,
            withoutTimestamps: true
        )
        let results = try await kit.transcribe(audioPath: file.path, decodeOptions: options)
        return results.map(\.text).joined(separator: " ")
            // Whisper writes markers such as [BLANK_AUDIO] for silence.
            .replacingOccurrences(of: "\\[[A-Z_ ]+\\]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Records the microphone to a temporary file, then hands it to Whisper. The file is deleted afterwards.
@MainActor
public final class WhisperRecorder {
    private var recorder: AVAudioRecorder?

    public init() {}

    public var isRecording: Bool { recorder != nil }

    /// Returns why recording could not start, or nil once it is running.
    public func start() async -> String? {
        let model = WhisperPreferences.model
        guard WhisperModels.shared.isInstalled(model) else {
            return "Download the Whisper model in Settings before dictating."
        }
        guard await Self.microphoneAllowed() else { return "Microphone access was denied." }
        guard recorder == nil else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
        ]
        do {
            let next = try AVAudioRecorder(url: file, settings: settings)
            guard next.record() else { return "The microphone could not start." }
            recorder = next
            return nil
        } catch {
            return "The microphone could not start: \(error.localizedDescription)"
        }
    }

    public func finish() async throws -> String {
        guard let recorder else { return "" }
        self.recorder = nil
        recorder.stop()
        let file = recorder.url
        defer { try? FileManager.default.removeItem(at: file) }
        guard let folder = WhisperModels.shared.folder(for: WhisperPreferences.model) else { return "" }
        return try await WhisperTranscriber.shared.transcribe(file: file, folder: folder, language: WhisperPreferences.language)
    }

    public func cancel() {
        guard let recorder else { return }
        self.recorder = nil
        recorder.stop()
        try? FileManager.default.removeItem(at: recorder.url)
    }

    nonisolated private static func microphoneAllowed() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }
}
