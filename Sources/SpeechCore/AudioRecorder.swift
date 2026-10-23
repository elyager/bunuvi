import AVFoundation
import Combine

/// Allows the recording lifecycle to be tested without opening the microphone.
package protocol DictationAudioRecording: AnyObject {
    var peak: Float { get }
    var levelPublisher: AnyPublisher<Float, Never> { get }
    func start(onSamples: (@Sendable ([Float]) -> Void)?) throws
    func stop() -> [Float]
}

/// Captures microphone audio and accumulates it as 16kHz mono Float32 samples,
/// the input format both transcription engines expect.
package final class AudioRecorder: ObservableObject, DictationAudioRecording {
    package init() {}
    @Published package var level: Float = 0
    package var levelPublisher: AnyPublisher<Float, Never> { $level.eraseToAnyPublisher() }

    package static let sampleRate = 16_000.0
    private static let maxSamples = Int(sampleRate) * 120 // 2 min cap

    /// Loudest absolute sample seen since start(); lets callers tell
    /// "user spoke" apart from "mic delivered silence".
    package private(set) var peak: Float = 0

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var converter: AVAudioConverter?
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false
    )!

    package func start(onSamples: (@Sendable ([Float]) -> Void)? = nil) throws {
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        peak = 0
        lock.unlock()

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        Log.audio.info("start: input format \(inputFormat.sampleRate, privacy: .public)Hz \(inputFormat.channelCount, privacy: .public)ch")
        guard inputFormat.sampleRate > 0 else {
            throw NSError(domain: "Bunuvi", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio input device"])
        }
        converter = AVAudioConverter(from: inputFormat, to: targetFormat)

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer, onSamples: onSamples)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            converter = nil
            throw error
        }
    }

    /// Stops capture and returns everything recorded since start().
    package func stop() -> [Float] {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        converter = nil
        DispatchQueue.main.async { self.level = 0 }
        lock.lock()
        defer { lock.unlock() }
        Log.audio.info("stop: \(self.samples.count, privacy: .public) samples (\(Double(self.samples.count) / Self.sampleRate, format: .fixed(precision: 2), privacy: .public)s), peak \(self.peak, format: .fixed(precision: 4), privacy: .public)")
        return samples
    }

    private func process(_ buffer: AVAudioPCMBuffer, onSamples: (@Sendable ([Float]) -> Void)?) {
        guard let converter else { return }
        let ratio = Self.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = out.floatChannelData, out.frameLength > 0 else { return }

        let chunk = UnsafeBufferPointer(start: channel[0], count: Int(out.frameLength))
        var sum: Float = 0
        var chunkPeak: Float = 0
        for sample in chunk {
            sum += sample * sample
            chunkPeak = max(chunkPeak, abs(sample))
        }
        lock.lock()
        let accepted = Array(chunk.prefix(max(0, Self.maxSamples - samples.count)))
        samples.append(contentsOf: accepted)
        peak = max(peak, chunkPeak)
        lock.unlock()

        if !accepted.isEmpty { onSamples?(accepted) }
        let rms = sqrt(sum / Float(chunk.count))
        DispatchQueue.main.async { self.level = min(1, rms * 12) }
    }
}
