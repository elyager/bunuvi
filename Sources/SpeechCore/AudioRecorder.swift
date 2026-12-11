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
    package static let tapBufferSize: AVAudioFrameCount = 1024
    private static let maxSamples = Int(sampleRate) * 120 // 2 min cap

    /// Loudest absolute sample seen since start(); lets callers tell
    /// "user spoke" apart from "mic delivered silence".
    package private(set) var peak: Float = 0

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private let converterLock = NSLock()
    private var samples: [Float] = []
    private var converter: AVAudioConverter?
    private var onSamples: (@Sendable ([Float]) -> Void)?
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false
    )!

    package func start(onSamples: (@Sendable ([Float]) -> Void)? = nil) throws {
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        peak = 0
        self.onSamples = onSamples
        lock.unlock()

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        Log.audio.info("start: input format \(inputFormat.sampleRate, privacy: .public)Hz \(inputFormat.channelCount, privacy: .public)ch")
        guard inputFormat.sampleRate > 0 else {
            throw NSError(domain: "Bunuvi", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio input device"])
        }
        converterLock.lock()
        converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        converterLock.unlock()

        input.installTap(onBus: 0, bufferSize: Self.tapBufferSize, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer, onSamples: onSamples)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            converterLock.lock()
            converter = nil
            converterLock.unlock()
            lock.lock()
            self.onSamples = nil
            lock.unlock()
            throw error
        }
    }

    /// Stops capture, flushes any resampler lookahead frames, and returns everything recorded since start().
    package func stop() -> [Float] {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        let flushed = flushConverter()
        lock.lock()
        let callback = onSamples
        onSamples = nil
        var acceptedFlush: [Float] = []
        if !flushed.isEmpty {
            let remaining = max(0, Self.maxSamples - samples.count)
            acceptedFlush = Array(flushed.prefix(remaining))
            if !acceptedFlush.isEmpty {
                samples.append(contentsOf: acceptedFlush)
                for sample in acceptedFlush {
                    peak = max(peak, abs(sample))
                }
            }
        }
        let recorded = samples
        let recordedPeak = peak
        lock.unlock()

        if !acceptedFlush.isEmpty { callback?(acceptedFlush) }
        DispatchQueue.main.async { self.level = 0 }
        Log.audio.info("stop: \(recorded.count, privacy: .public) samples (\(Double(recorded.count) / Self.sampleRate, format: .fixed(precision: 2), privacy: .public)s), peak \(recordedPeak, format: .fixed(precision: 4), privacy: .public)")
        return recorded
    }

    private func flushConverter() -> [Float] {
        converterLock.lock()
        let activeConverter = converter
        converter = nil
        defer { converterLock.unlock() }
        guard let activeConverter else { return [] }

        var drained: [Float] = []
        let capacity: AVAudioFrameCount = 512
        for _ in 0..<8 {
            guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { break }
            var error: NSError?
            let status = activeConverter.convert(to: out, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if error != nil || out.frameLength == 0 { break }
            if let channel = out.floatChannelData {
                let chunk = UnsafeBufferPointer(start: channel[0], count: Int(out.frameLength))
                drained.append(contentsOf: chunk)
            }
            if status == .endOfStream { break }
        }
        return drained
    }

    private func process(_ buffer: AVAudioPCMBuffer, onSamples: (@Sendable ([Float]) -> Void)?) {
        let ratio = Self.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

        converterLock.lock()
        guard let converter else {
            converterLock.unlock()
            return
        }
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
        converterLock.unlock()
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
