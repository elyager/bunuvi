import Foundation
import MLX
import MLXAudioSTT

/// Qwen3-ASR 1.7B (8-bit), running locally on Apple Silicon through MLX.
/// Actor isolation keeps model inference off the main actor and serializes GPU use.
package actor QwenTranscriber: Transcriber {
    package static let modelID = "mlx-community/Qwen3-ASR-1.7B-8bit"
    private var model: Qwen3ASRModel?
    package init() {}

    package func prepare() async throws {
        guard model == nil else { return }
        do {
            model = try await Qwen3ASRModel.fromPretrained(Self.modelID)
        } catch {
            throw TranscriberError.modelLoadFailed(error.localizedDescription)
        }
    }

    package func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        guard let model else {
            throw TranscriberError.modelLoadFailed("Qwen not prepared")
        }
        guard !samples.isEmpty else { return "" }
        let hint: String? = switch language {
        case .auto: nil
        case .en: "English"
        case .es: "Spanish"
        }
        // Bound each encoder pass for long hands-free recordings. The runtime
        // splits at low-energy boundaries and joins the resulting transcripts.
        let tokenLimit = 8192
        let output = model.generate(
            audio: MLXArray(samples), maxTokens: tokenLimit, language: hint, chunkDuration: 30
        )
        guard output.generationTokens < tokenLimit else {
            throw TranscriberError.inferenceFailed("Qwen reached its output limit. Try a shorter recording.")
        }
        return output.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
