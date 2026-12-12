import AVFoundation
import Combine
import Foundation

/// Completed audio capture backed either by a temporary `.f32` file on disk
/// (little-endian 16 kHz mono Float32) or by in-memory samples for tests.
package final class RecordedAudio: @unchecked Sendable {
    package let sampleCount: Int
    package let fileURL: URL?
    private let inMemorySamples: [Float]?
    private let ownsFile: Bool

    package var isEmpty: Bool { sampleCount == 0 }
    package var durationSeconds: Double { Double(sampleCount) / AudioRecorder.sampleRate }

    package init(samples: [Float]) {
        self.sampleCount = samples.count
        self.fileURL = nil
        self.inMemorySamples = samples
        self.ownsFile = false
    }

    package init(fileURL: URL, sampleCount: Int, ownsFile: Bool = true) {
        self.sampleCount = sampleCount
        self.fileURL = fileURL
        self.inMemorySamples = nil
        self.ownsFile = ownsFile
    }

    deinit {
        if ownsFile, let fileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    package func loadSamples() throws -> [Float] {
        if let inMemorySamples { return inMemorySamples }
        guard let fileURL, sampleCount > 0 else { return [] }
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        let count = data.count / MemoryLayout<Float>.stride
        guard count > 0 else { return [] }
        return data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Float.self)
            return Array(ptr.prefix(count))
        }
    }
}

/// Allows the recording lifecycle to be tested without opening the microphone.
package protocol DictationAudioRecording: AnyObject {
    var peak: Float { get }
    var levelPublisher: AnyPublisher<Float, Never> { get }
    func start(onSamples: (@Sendable ([Float]) -> Void)?) throws
    func stop() -> [Float]
    func stopRecording() -> RecordedAudio
}

package extension DictationAudioRecording {
    func stopRecording() -> RecordedAudio {
        RecordedAudio(samples: stop())
    }
}

/// Captures microphone audio as 16 kHz mono Float32 samples streamed to a temporary `.f32` file on disk.
package final class AudioRecorder: ObservableObject, DictationAudioRecording {
    package init() {}
    @Published package var level: Float = 0
    package var levelPublisher: AnyPublisher<Float, Never> { $level.eraseToAnyPublisher() }

    package static let sampleRate = 16_000.0
    package static let tapBufferSize: AVAudioFrameCount = 1024
    package static let maxRecordingDurationSeconds = 3600 // 1 hour cap
    private static let maxSamples = Int(sampleRate) * maxRecordingDurationSeconds
    private static let diskFlushSampleThreshold = Int(sampleRate) // flush ~1 s (64 KB) chunks

    package private(set) var peak: Float = 0

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private let converterLock = NSLock()
    private let writerQueue = DispatchQueue(label: "dev.elyager.bunuvi.audio-writer", qos: .utility)
    private var sampleCount = 0
    private var pendingWriteSamples: [Float] = []
    private var recordingFileURL: URL?
    private var recordingFileHandle: FileHandle?
    private var writeFailed = false
    private var converter: AVAudioConverter?
    private var onSamples: (@Sendable ([Float]) -> Void)?
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false
    )!

    deinit {
        writerQueue.sync {
            try? recordingFileHandle?.close()
            recordingFileHandle = nil
            if let url = recordingFileURL {
                try? FileManager.default.removeItem(at: url)
                recordingFileURL = nil
            }
        }
    }

    package func start(onSamples: (@Sendable ([Float]) -> Void)? = nil) throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bunuvi-rec-\(UUID().uuidString).f32")
        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
            throw NSError(domain: "Bunuvi", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not create temporary audio file"])
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: tempURL)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }

        writerQueue.sync {
            try? recordingFileHandle?.close()
            if let previousURL = recordingFileURL {
                try? FileManager.default.removeItem(at: previousURL)
            }
            recordingFileURL = tempURL
            recordingFileHandle = handle
            writeFailed = false
        }

        lock.withLock {
            sampleCount = 0
            pendingWriteSamples.removeAll(keepingCapacity: false)
            peak = 0
            self.onSamples = onSamples
        }

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        Log.audio.info("start: input format \(inputFormat.sampleRate, privacy: .public)Hz \(inputFormat.channelCount, privacy: .public)ch")
        guard inputFormat.sampleRate > 0 else {
            cleanupTempFileSync()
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
            cleanupTempFileSync()
            throw error
        }
    }

    package func stop() -> [Float] {
        let recording = stopRecording()
        return (try? recording.loadSamples()) ?? []
    }

    package func stopRecording() -> RecordedAudio {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        let flushed = flushConverter()
        let (callback, acceptedFlush, remainingToWrite, recordedCount, recordedPeak) = lock.withLock {
            () -> ((@Sendable ([Float]) -> Void)?, [Float], [Float], Int, Float) in
            let cb = onSamples
            onSamples = nil
            let (accepted, _) = appendLocked(flushed, forceFlush: false)
            let remaining = pendingWriteSamples
            pendingWriteSamples.removeAll(keepingCapacity: false)
            return (cb, accepted, remaining, sampleCount, peak)
        }

        if !acceptedFlush.isEmpty { callback?(acceptedFlush) }
        DispatchQueue.main.async { self.level = 0 }

        let (fileURL, failed): (URL?, Bool) = writerQueue.sync {
            if !remainingToWrite.isEmpty {
                writeSamplesLocked(remainingToWrite)
            }
            try? recordingFileHandle?.close()
            recordingFileHandle = nil
            let url = recordingFileURL
            recordingFileURL = nil
            let didFail = writeFailed
            writeFailed = false
            return (url, didFail)
        }

        Log.audio.info("stop: \(recordedCount, privacy: .public) samples (\(Double(recordedCount) / Self.sampleRate, format: .fixed(precision: 2), privacy: .public)s), peak \(recordedPeak, format: .fixed(precision: 4), privacy: .public)")

        if failed || fileURL == nil || recordedCount == 0 {
            if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
            return RecordedAudio(samples: [])
        }
        return RecordedAudio(fileURL: fileURL!, sampleCount: recordedCount, ownsFile: true)
    }

    private func cleanupTempFileSync() {
        writerQueue.sync {
            try? recordingFileHandle?.close()
            recordingFileHandle = nil
            if let url = recordingFileURL {
                try? FileManager.default.removeItem(at: url)
                recordingFileURL = nil
            }
            writeFailed = false
        }
    }

    private func appendLocked<S: Collection>(_ chunk: S, forceFlush: Bool) -> (accepted: [Float], toFlush: [Float]) where S.Element == Float {
        let accepted = Array(chunk.prefix(max(0, Self.maxSamples - sampleCount)))
        guard !accepted.isEmpty else { return ([], []) }
        sampleCount += accepted.count
        for sample in accepted { peak = max(peak, abs(sample)) }
        pendingWriteSamples.append(contentsOf: accepted)
        if forceFlush || pendingWriteSamples.count >= Self.diskFlushSampleThreshold {
            let toFlush = pendingWriteSamples
            pendingWriteSamples.removeAll(keepingCapacity: true)
            return (accepted, toFlush)
        }
        return (accepted, [])
    }

    private func enqueueDiskWrite(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        writerQueue.async { [weak self] in
            self?.writeSamplesLocked(samples)
        }
    }

    private func writeSamplesLocked(_ samples: [Float]) {
        guard !writeFailed, let handle = recordingFileHandle else { return }
        do {
            try samples.withUnsafeBytes { bytes in
                try handle.write(contentsOf: bytes)
            }
        } catch {
            writeFailed = true
            Log.audio.error("audio disk write failed: \(error.localizedDescription, privacy: .public)")
        }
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
        let (accepted, toFlush) = lock.withLock { appendLocked(chunk, forceFlush: false) }
        if !toFlush.isEmpty { enqueueDiskWrite(toFlush) }
        if !accepted.isEmpty { onSamples?(accepted) }
        let rms = sqrt(chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count))
        DispatchQueue.main.async { self.level = min(1, rms * 12) }
    }
}
