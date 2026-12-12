import AVFoundation
import Combine

/// Allows the recording lifecycle to be tested without opening the microphone.
package protocol DictationAudioRecording: AnyObject {
    var peak: Float { get }
    var levelPublisher: AnyPublisher<Float, Never> { get }
    func start(onSamples: (@Sendable ([Float]) -> Void)?) throws
    func stop() -> [Float]
}

/// Captures microphone audio as 16 kHz mono Float32 samples.
package final class AudioRecorder: ObservableObject, DictationAudioRecording {
    package init() {}
    @Published package var level: Float = 0
    package var levelPublisher: AnyPublisher<Float, Never> { $level.eraseToAnyPublisher() }

    package static let sampleRate = 16_000.0
    package static let tapBufferSize: AVAudioFrameCount = 1024
    private static let maxSamples = Int(sampleRate) * 120 // 2 min cap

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
        lock.withLock {
            samples.removeAll(keepingCapacity: true)
            peak = 0
            self.onSamples = onSamples
        }

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        Log.audio.info("start: input format \(inputFormat.sampleRate, privacy: .public)Hz \(inputFormat.channelCount, privacy: .public)ch")
        guard inputFormat.sampleRate > 0 else {
            throw NSError(domain: "Bunuvi", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio input device"])
        }
        converterLock.withLock { converter = AVAudioConverter(from: inputFormat, to: targetFormat) }

        input.installTap(onBus: 0, bufferSize: Self.tapBufferSize, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer, onSamples: onSamples)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            converterLock.withLock { converter = nil }
            lock.withLock { self.onSamples = nil }
            throw error
        }
    }

    package func stop() -> [Float] {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        let flushed = flushConverter()
        let (callback, acceptedFlush, recorded, recordedPeak) = lock.withLock { () -> ((@Sendable ([Float]) -> Void)?, [Float], [Float], Float) in
            let cb = onSamples
            onSamples = nil
            let accepted = appendLocked(flushed)
            return (cb, accepted, samples, peak)
        }

        if !acceptedFlush.isEmpty { callback?(acceptedFlush) }
        DispatchQueue.main.async { self.level = 0 }
        Log.audio.info("stop: \(recorded.count, privacy: .public) samples (\(Double(recorded.count) / Self.sampleRate, format: .fixed(precision: 2), privacy: .public)s), peak \(recordedPeak, format: .fixed(precision: 4), privacy: .public)")
        return recorded
    }

    private func appendLocked<S: Collection>(_ chunk: S) -> [Float] where S.Element == Float {
        let accepted = Array(chunk.prefix(max(0, Self.maxSamples - samples.count)))
        guard !accepted.isEmpty else { return [] }
        samples.append(contentsOf: accepted)
        for sample in accepted { peak = max(peak, abs(sample)) }
        return accepted
    }

    private func flushConverter() -> [Float] {
        converterLock.withLock {
            guard let activeConverter = converter else { return [] }
            converter = nil
            var drained: [Float] = []
            for _ in 0..<8 {
                guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 512) else { break }
                var error: NSError?
                let status = activeConverter.convert(to: out, error: &error) { _, outStatus in
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if error != nil || out.frameLength == 0 { break }
                if let channel = out.floatChannelData {
                    drained.append(contentsOf: UnsafeBufferPointer(start: channel[0], count: Int(out.frameLength)))
                }
                if status == .endOfStream { break }
            }
            return drained
        }
    }

    private func process(_ buffer: AVAudioPCMBuffer, onSamples: (@Sendable ([Float]) -> Void)?) {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * (Self.sampleRate / buffer.format.sampleRate)) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

        var error: NSError?
        let ok: Bool = converterLock.withLock {
            guard let converter else { return false }
            var consumed = false
            converter.convert(to: out, error: &error) { _, status in
                if consumed { status.pointee = .noDataNow; return nil }
                consumed = true; status.pointee = .haveData; return buffer
            }
            return true
        }
        guard ok, error == nil, let channel = out.floatChannelData, out.frameLength > 0 else { return }

        let chunk = UnsafeBufferPointer(start: channel[0], count: Int(out.frameLength))
        let accepted = lock.withLock { appendLocked(chunk) }
        if !accepted.isEmpty { onSamples?(accepted) }
        let rms = sqrt(chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count))
        DispatchQueue.main.async { self.level = min(1, rms * 12) }
    }
}
