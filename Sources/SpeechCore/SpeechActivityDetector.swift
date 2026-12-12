import FluidAudio
import Foundation

/// Tracks a dynamic room noise floor so ultra-quiet whispering is detected in quiet rooms
/// while steady ambient noise (HVAC, fans, cafes) raises the gate automatically.
package struct AdaptiveNoiseFloor: Sendable, Equatable {
    package static let defaultMinSpeechRMS: Float = 0.001
    package static let defaultInitialFloor: Float = 0.0012
    package static let defaultSNRMultiplier: Float = 2.5

    package let minSpeechRMS: Float
    package let snrMultiplier: Float
    package private(set) var noiseFloor: Float

    private let minFloor: Float = 0.0003
    private let maxFloor: Float = 0.05

    package init(
        minSpeechRMS: Float = defaultMinSpeechRMS,
        initialFloor: Float = defaultInitialFloor,
        snrMultiplier: Float = defaultSNRMultiplier
    ) {
        self.minSpeechRMS = minSpeechRMS
        self.snrMultiplier = snrMultiplier
        self.noiseFloor = min(max(initialFloor, minFloor), maxFloor)
    }

    /// Current RMS threshold above which audio is considered speech-level energy.
    package var threshold: Float {
        max(minSpeechRMS, noiseFloor * snrMultiplier)
    }

    /// Evaluates one chunk's RMS energy and adapts the noise floor.
    @discardableResult
    package mutating func evaluate(rms: Float, isConfirmedNonSpeech: Bool = false) -> Bool {
        let activeThreshold = threshold
        let aboveThreshold = rms >= activeThreshold
        if isConfirmedNonSpeech || !aboveThreshold {
            // Drop quickly when the room gets quieter; rise moderately when ambient noise rises.
            let alpha: Float = rms < noiseFloor ? 0.15 : 0.05
            noiseFloor = min(max(noiseFloor + alpha * (rms - noiseFloor), minFloor), maxFloor)
            return false
        } else {
            // Very slow upward drift so continuous non-speech hum without VAD eventually adapts.
            let alpha: Float = 0.004
            noiseFloor = min(max(noiseFloor + alpha * (rms - noiseFloor), minFloor), maxFloor)
            return true
        }
    }

    package mutating func reset(initialFloor: Float = defaultInitialFloor) {
        noiseFloor = min(max(initialFloor, minFloor), maxFloor)
    }
}

/// Neural voice activity detector interface so streaming transcribers can distinguish
/// human speech (including quiet whispers) from loud non-speech background noise.
package protocol VoiceActivityDetector: Actor {
    func prepare() async throws
    func reset() async
    /// Feeds 16 kHz mono Float32 samples and returns the latest speech probability in `[0, 1]`,
    /// or `nil` when fewer than one full VAD frame has accumulated.
    func speechProbability(for samples: [Float]) async -> Float?
}

/// CoreML Silero VAD backed by FluidAudio, with gentle AGC pre-conditioning for quiet whispers.
package actor SileroVoiceActivityDetector: VoiceActivityDetector {
    private var manager: VadManager?
    private var streamState: VadStreamState?
    private var buffer: [Float] = []
    private var unavailable = false

    private static let frameSize = VadManager.chunkSize // 4096 samples (256 ms at 16 kHz)
    private static let agcMinPeak: Float = 0.001
    private static let agcTriggerPeak: Float = 0.15
    private static let agcTargetPeak: Float = 0.25
    private static let agcMaxGain: Float = 20.0

    package init() {}

    package func prepare() async throws {
        guard manager == nil, !unavailable else { return }
        do {
            let config = VadConfig(defaultThreshold: 0.35, computeUnits: .cpuAndNeuralEngine)
            let vad = try await VadManager(config: config)
            self.manager = vad
            self.streamState = await vad.makeStreamState()
        } catch {
            unavailable = true
            Log.asr.error("Silero VAD unavailable, falling back to adaptive noise floor: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    package func reset() async {
        buffer.removeAll(keepingCapacity: true)
        if let manager {
            streamState = await manager.makeStreamState()
        }
    }

    package func speechProbability(for samples: [Float]) async -> Float? {
        guard let manager, var state = streamState, !samples.isEmpty else { return nil }
        buffer.append(contentsOf: samples)
        guard buffer.count >= Self.frameSize else { return nil }

        var maxProb: Float?
        while buffer.count >= Self.frameSize {
            let rawFrame = Array(buffer.prefix(Self.frameSize))
            buffer.removeFirst(Self.frameSize)
            let conditioned = Self.conditionForWhisper(rawFrame)
            do {
                let result = try await manager.processStreamingChunk(conditioned, state: state)
                state = result.state
                maxProb = max(maxProb ?? 0, result.probability)
            } catch {
                Log.asr.error("Silero VAD chunk failed: \(error.localizedDescription, privacy: .public)")
                break
            }
        }
        streamState = state
        return maxProb
    }

    /// Gently boosts quiet non-silent frames (e.g., whispers) so Silero VAD can detect
    /// speech formants without amplifying dead silence.
    package static func conditionForWhisper(_ frame: [Float]) -> [Float] {
        var peak: Float = 0
        for sample in frame {
            let a = abs(sample)
            if a > peak { peak = a }
        }
        guard peak >= agcMinPeak, peak < agcTriggerPeak else { return frame }
        let gain = min(agcMaxGain, agcTargetPeak / peak)
        return frame.map { max(-1.0, min(1.0, $0 * gain)) }
    }
}
