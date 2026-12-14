import Foundation
#if os(macOS)
import MLX
import MLXAudioSTT

/// Qwen3-ASR 1.7B (8-bit), running locally on Apple Silicon through MLX.
public actor QwenTranscriber: Transcriber {
    public static let modelID = "mlx-community/Qwen3-ASR-1.7B-8bit"
    private var model: Qwen3ASRModel?
    public init() {}

    public func prepare() async throws {
        guard model == nil else { return }
        do { model = try await Qwen3ASRModel.fromPretrained(Self.modelID) }
        catch { throw TranscriberError.modelLoadFailed(error.localizedDescription) }
    }

    public func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        guard let model else { throw TranscriberError.modelLoadFailed("Speech recognition is not ready") }
        guard !samples.isEmpty else { return "" }
        let hint: String? = language == .auto ? nil : language.englishName
        let tokenLimit = 8192
        let output = model.generate(audio: MLXArray(samples), maxTokens: tokenLimit, language: hint, chunkDuration: 30)
        guard output.generationTokens < tokenLimit else {
            throw TranscriberError.inferenceFailed("Transcription reached its output limit. Try a shorter recording.")
        }
        return output.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#else
public actor QwenTranscriber: Transcriber {
    public static let modelID = "mlx-community/Qwen3-ASR-1.7B-8bit"
    public init() {}

    public func prepare() async throws {
        throw TranscriberError.modelLoadFailed("Qwen3-ASR requires macOS")
    }

    public func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        throw TranscriberError.modelLoadFailed("Qwen3-ASR requires macOS")
    }
}
#endif
