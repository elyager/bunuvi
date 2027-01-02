import AVFoundation
import Combine
import CoreAudio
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

    /// Represents a live-streamed capture whose audio was consumed incrementally and not retained.
    package init(sampleCount: Int) {
        self.sampleCount = sampleCount
        self.fileURL = nil
        self.inMemorySamples = nil
        self.ownsFile = false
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

/// Controls whether captured audio is persisted to a temp file, whether a max duration applies,
/// and whether Apple's Voice Processing I/O (noise suppression) is enabled on the microphone input.
package struct AudioCaptureOptions: Sendable, Equatable {
    package let persistToDisk: Bool
    package let maxDurationSeconds: Int?
    package let voiceIsolation: Bool

    package init(
        persistToDisk: Bool = true,
        maxDurationSeconds: Int? = AudioRecorder.maxRecordingDurationSeconds,
        voiceIsolation: Bool = false
    ) {
        self.persistToDisk = persistToDisk
        self.maxDurationSeconds = maxDurationSeconds
        self.voiceIsolation = voiceIsolation
    }

    package static let batch = AudioCaptureOptions(
        persistToDisk: true,
        maxDurationSeconds: AudioRecorder.maxRecordingDurationSeconds,
        voiceIsolation: false
    )
    package static let liveStream = AudioCaptureOptions(
        persistToDisk: false,
        maxDurationSeconds: nil,
        voiceIsolation: false
    )
}

/// Allows the recording lifecycle to be tested without opening the microphone.
package protocol DictationAudioRecording: AnyObject {
    var peak: Float { get }
    var levelPublisher: AnyPublisher<Float, Never> { get }
    var prefersAsyncLifecycle: Bool { get }
    var isUsingBluetoothInput: Bool { get }
    func warmUp(voiceIsolation: Bool)
    func start(onSamples: (@Sendable ([Float]) -> Void)?) throws
    func start(options: AudioCaptureOptions, onSamples: (@Sendable ([Float]) -> Void)?) throws
    func startAsync(options: AudioCaptureOptions, onSamples: (@Sendable ([Float]) -> Void)?) async throws
    func stop() -> [Float]
    func stopRecording() -> RecordedAudio
    func stopRecordingAsync() async -> RecordedAudio
}

package extension DictationAudioRecording {
    var prefersAsyncLifecycle: Bool { false }
    var isUsingBluetoothInput: Bool { false }
    func warmUp(voiceIsolation: Bool) {}

    func start(options: AudioCaptureOptions, onSamples: (@Sendable ([Float]) -> Void)?) throws {
        try start(onSamples: onSamples)
    }

    func startAsync(options: AudioCaptureOptions, onSamples: (@Sendable ([Float]) -> Void)?) async throws {
        try start(options: options, onSamples: onSamples)
    }

    func stopRecording() -> RecordedAudio {
        RecordedAudio(samples: stop())
    }

    func stopRecordingAsync() async -> RecordedAudio {
        stopRecording()
    }
}

/// Captures microphone audio as 16 kHz mono Float32 samples streamed to a temporary `.f32` file on disk.
/// Pre-warms `AVAudioEngine` on a dedicated serial queue only when safe to keep idle (no Voice
/// Processing I/O, which would duck system audio while idle, and no Bluetooth input).
package final class AudioRecorder: ObservableObject, DictationAudioRecording, @unchecked Sendable {
    @Published package var level: Float = 0
    package var levelPublisher: AnyPublisher<Float, Never> { $level.eraseToAnyPublisher() }
    package var prefersAsyncLifecycle: Bool { true }
    package var isUsingBluetoothInput: Bool { lock.withLock { activeInputIsBluetooth } }

    package static let sampleRate = 16_000.0
    package static let tapBufferSize: AVAudioFrameCount = 1024
    package static let maxRecordingDurationSeconds = 3600 // 1 hour cap
    private static let diskFlushSampleThreshold = Int(sampleRate) // flush ~1 s (64 KB) chunks
    private static let levelPublishIntervalNs: UInt64 = 50_000_000 // ~20 Hz UI level updates

    package private(set) var peak: Float = 0

    private static let engineQueueKey = DispatchSpecificKey<Void>()

    private let engineQueue = DispatchQueue(label: "dev.elyager.bunuvi.audio-engine", qos: .userInteractive)
    private let writerQueue = DispatchQueue(label: "dev.elyager.bunuvi.audio-writer", qos: .utility)
    private let lock = NSLock()
    private let converterLock = NSLock()

    // Owned exclusively by `engineQueue`.
    private var engine: AVAudioEngine?
    private var engineVoiceIsolation: Bool?
    private var requestedVoiceIsolation: Bool?
    private var engineDeviceID: AudioDeviceID?
    private var needsEngineRebuild = false
    private var isRecording = false
    private var configChangeObserver: NSObjectProtocol?
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?

    private var sampleCount = 0
    private var persistToDisk = true
    private var maxSamples: Int? = Int(sampleRate) * maxRecordingDurationSeconds
    private var pendingWriteSamples: [Float] = []
    private var recordingFileURL: URL?
    private var recordingFileHandle: FileHandle?
    private var writeFailed = false
    private var converter: AVAudioConverter?
    private var onSamples: (@Sendable ([Float]) -> Void)?
    private var lastLevelPublishUptimeNs: UInt64 = 0
    private var activeInputIsBluetooth = false
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false
    )!

    package init() {
        engineQueue.setSpecific(key: Self.engineQueueKey, value: ())
        installDefaultInputDeviceListener()
    }

    deinit {
        removeDefaultInputDeviceListener()
        if DispatchQueue.getSpecific(key: Self.engineQueueKey) != nil {
            teardownEngineOnQueue()
        } else {
            engineQueue.sync {
                teardownEngineOnQueue()
            }
        }
        writerQueue.sync {
            try? recordingFileHandle?.close()
            recordingFileHandle = nil
            if let url = recordingFileURL {
                try? FileManager.default.removeItem(at: url)
                recordingFileURL = nil
            }
        }
    }

    package func warmUp(voiceIsolation: Bool) {
        engineQueue.async { [weak self] in
            guard let self, !self.isRecording else { return }
            self.requestedVoiceIsolation = voiceIsolation
            let currentDeviceID = Self.defaultInputDeviceID()
            let isBluetooth = Self.isBluetoothDevice(currentDeviceID)
            guard Self.shouldKeepEngineWarm(voiceIsolation: voiceIsolation, isBluetooth: isBluetooth) else {
                // Keeping VoiceProcessingIO prepared while idle activates macOS system-wide audio
                // ducking even when not recording; keeping Bluetooth warm can hold the headset mic.
                self.teardownEngineOnQueue()
                Log.audio.info("skipping idle warm-up (voiceIsolation=\(voiceIsolation, privacy: .public), bluetooth=\(isBluetooth, privacy: .public))")
                return
            }
            let start = ContinuousClock.now
            do {
                _ = try self.ensurePreparedEngineOnQueue(voiceIsolation: voiceIsolation, forceRebuild: false)
                Log.audio.info("warm-up ready (voiceIsolation=\(voiceIsolation, privacy: .public)) in \(String(describing: ContinuousClock.now - start), privacy: .public)")
            } catch {
                Log.audio.error("warm-up failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    package func start(onSamples: (@Sendable ([Float]) -> Void)? = nil) throws {
        try start(options: .batch, onSamples: onSamples)
    }

    package func start(options: AudioCaptureOptions, onSamples: (@Sendable ([Float]) -> Void)? = nil) throws {
        try engineQueue.sync {
            try startOnQueue(options: options, onSamples: onSamples)
        }
    }

    package func startAsync(options: AudioCaptureOptions, onSamples: (@Sendable ([Float]) -> Void)? = nil) async throws {
        try await withCheckedThrowingContinuation { continuation in
            engineQueue.async {
                do {
                    try self.startOnQueue(options: options, onSamples: onSamples)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    package func stop() -> [Float] {
        let recording = stopRecording()
        return (try? recording.loadSamples()) ?? []
    }

    package func stopRecording() -> RecordedAudio {
        engineQueue.sync {
            stopRecordingOnQueue()
        }
    }

    package func stopRecordingAsync() async -> RecordedAudio {
        await withCheckedContinuation { continuation in
            engineQueue.async {
                let recording = self.stopRecordingOnQueue()
                continuation.resume(returning: recording)
            }
        }
    }

    private func startOnQueue(options: AudioCaptureOptions, onSamples: (@Sendable ([Float]) -> Void)?) throws {
        let startTime = ContinuousClock.now
        var newTempURL: URL?
        var newHandle: FileHandle?
        if options.persistToDisk {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("bunuvi-rec-\(UUID().uuidString).f32")
            guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
                throw NSError(domain: "Bunuvi", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not create temporary audio file"])
            }
            do {
                newHandle = try FileHandle(forWritingTo: tempURL)
                newTempURL = tempURL
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                throw error
            }
        }

        writerQueue.sync {
            try? recordingFileHandle?.close()
            if let previousURL = recordingFileURL {
                try? FileManager.default.removeItem(at: previousURL)
            }
            recordingFileURL = newTempURL
            recordingFileHandle = newHandle
            writeFailed = false
        }

        let resolvedMaxSamples = options.maxDurationSeconds.map { max(0, Int(Self.sampleRate) * $0) }
        lock.withLock {
            sampleCount = 0
            persistToDisk = options.persistToDisk
            maxSamples = resolvedMaxSamples
            pendingWriteSamples.removeAll(keepingCapacity: false)
            peak = 0
            lastLevelPublishUptimeNs = 0
            self.onSamples = onSamples
        }

        do {
            try startEngineOnQueue(voiceIsolation: options.voiceIsolation, onSamples: onSamples, forceRebuild: false)
        } catch {
            // If a previously warmed engine became stale (e.g. after sleep or Bluetooth reconnect),
            // rebuild once before failing.
            Log.audio.info("start failed on warm engine (\(error.localizedDescription, privacy: .public)); rebuilding")
            do {
                try startEngineOnQueue(voiceIsolation: options.voiceIsolation, onSamples: onSamples, forceRebuild: true)
            } catch {
                teardownEngineOnQueue()
                converterLock.withLock { converter = nil }
                lock.withLock { self.onSamples = nil }
                cleanupTempFileSync()
                throw error
            }
        }

        isRecording = true
        Log.audio.info("start completed in \(String(describing: ContinuousClock.now - startTime), privacy: .public)")
    }

    private func startEngineOnQueue(
        voiceIsolation: Bool,
        onSamples: (@Sendable ([Float]) -> Void)?,
        forceRebuild: Bool
    ) throws {
        let activeEngine = try ensurePreparedEngineOnQueue(voiceIsolation: voiceIsolation, forceRebuild: forceRebuild)
        let input = activeEngine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        Log.audio.info("start: input format \(inputFormat.sampleRate, privacy: .public)Hz \(inputFormat.channelCount, privacy: .public)ch")
        guard inputFormat.sampleRate > 0 else {
            throw NSError(domain: "Bunuvi", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio input device"])
        }
        converterLock.withLock { converter = Self.makeConverter(from: inputFormat, to: targetFormat) }

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: Self.tapBufferSize, format: nil) { [weak self] buffer, _ in
            self?.process(buffer, onSamples: onSamples)
        }
        do {
            try activeEngine.start()
        } catch {
            input.removeTap(onBus: 0)
            activeEngine.stop()
            throw error
        }
    }

    package static func effectiveVoiceIsolation(requested: Bool, isBluetooth: Bool) -> Bool {
        requested && !isBluetooth
    }

    package static func shouldKeepEngineWarm(voiceIsolation: Bool, isBluetooth: Bool) -> Bool {
        !effectiveVoiceIsolation(requested: voiceIsolation, isBluetooth: isBluetooth) && !isBluetooth
    }

    private func ensurePreparedEngineOnQueue(voiceIsolation: Bool, forceRebuild: Bool) throws -> AVAudioEngine {
        let currentDeviceID = Self.defaultInputDeviceID()
        let isBluetooth = Self.isBluetoothDevice(currentDeviceID)
        let effectiveVoiceIsolation = Self.effectiveVoiceIsolation(requested: voiceIsolation, isBluetooth: isBluetooth)
        lock.withLock { activeInputIsBluetooth = isBluetooth }
        if !forceRebuild,
           !needsEngineRebuild,
           let existing = engine,
           engineVoiceIsolation == effectiveVoiceIsolation,
           engineDeviceID == currentDeviceID,
           existing.inputNode.outputFormat(forBus: 0).sampleRate > 0 {
            return existing
        }

        teardownEngineOnQueue()
        let newEngine = AVAudioEngine()
        let input = newEngine.inputNode
        if effectiveVoiceIsolation {
            do {
                try input.setVoiceProcessingEnabled(true)
                input.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                    enableAdvancedDucking: false,
                    duckingLevel: .min
                )
                Log.audio.info("voice isolation enabled (ducking=min)")
            } catch {
                Log.audio.error("could not set voice isolation=true: \(error.localizedDescription, privacy: .public)")
            }
        } else if voiceIsolation && isBluetooth {
            Log.audio.info("skipping VoiceProcessingIO on Bluetooth input to avoid silent capture")
        }
        guard input.outputFormat(forBus: 0).sampleRate > 0 else {
            throw NSError(domain: "Bunuvi", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio input device"])
        }
        newEngine.prepare()

        engine = newEngine
        engineVoiceIsolation = effectiveVoiceIsolation
        requestedVoiceIsolation = voiceIsolation
        engineDeviceID = currentDeviceID
        needsEngineRebuild = false
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { [weak self] _ in
            self?.engineQueue.async { [weak self] in
                guard let self else { return }
                self.needsEngineRebuild = true
                if !self.isRecording {
                    self.teardownEngineOnQueue()
                }
            }
        }
        return newEngine
    }

    private func teardownEngineOnQueue() {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        if let existing = engine {
            existing.inputNode.removeTap(onBus: 0)
            existing.stop()
            existing.reset()
            engine = nil
        }
        engineVoiceIsolation = nil
        engineDeviceID = nil
    }

    private func stopRecordingOnQueue() -> RecordedAudio {
        let stopStart = ContinuousClock.now
        if let activeEngine = engine {
            activeEngine.inputNode.removeTap(onBus: 0)
            activeEngine.stop()
            let isBluetooth = lock.withLock { activeInputIsBluetooth }
            let keepWarm = Self.shouldKeepEngineWarm(
                voiceIsolation: requestedVoiceIsolation ?? (engineVoiceIsolation ?? false),
                isBluetooth: isBluetooth
            )
            if needsEngineRebuild || !keepWarm {
                teardownEngineOnQueue()
            }
        }
        isRecording = false

        let flushed = flushConverter()
        let (callback, acceptedFlush, remainingToWrite, recordedCount, recordedPeak, wasPersisting) = lock.withLock {
            () -> ((@Sendable ([Float]) -> Void)?, [Float], [Float], Int, Float, Bool) in
            let cb = onSamples
            onSamples = nil
            let (accepted, _) = appendLocked(flushed, forceFlush: false)
            let remaining = pendingWriteSamples
            pendingWriteSamples.removeAll(keepingCapacity: false)
            return (cb, accepted, remaining, sampleCount, peak, persistToDisk)
        }

        if !acceptedFlush.isEmpty { callback?(acceptedFlush) }
        DispatchQueue.main.async { self.level = 0 }

        let (fileURL, failed): (URL?, Bool) = writerQueue.sync {
            if wasPersisting, !remainingToWrite.isEmpty {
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

        Log.audio.info("stop: \(recordedCount, privacy: .public) samples (\(Double(recordedCount) / Self.sampleRate, format: .fixed(precision: 2), privacy: .public)s), peak \(recordedPeak, format: .fixed(precision: 4), privacy: .public) in \(String(describing: ContinuousClock.now - stopStart), privacy: .public)")

        if !wasPersisting {
            if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
            return RecordedAudio(sampleCount: recordedCount)
        }
        if failed || fileURL == nil || recordedCount == 0 {
            if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
            return RecordedAudio(samples: [])
        }
        return RecordedAudio(fileURL: fileURL!, sampleCount: recordedCount, ownsFile: true)
    }

    private func installDefaultInputDeviceListener() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.needsEngineRebuild = true
            if !self.isRecording {
                let previousVI = self.requestedVoiceIsolation
                self.teardownEngineOnQueue()
                if let previousVI {
                    let isBluetooth = Self.isBluetoothDevice(Self.defaultInputDeviceID())
                    if Self.shouldKeepEngineWarm(voiceIsolation: previousVI, isBluetooth: isBluetooth) {
                        _ = try? self.ensurePreparedEngineOnQueue(voiceIsolation: previousVI, forceRebuild: true)
                    }
                }
            }
        }
        defaultDeviceListener = listener
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            engineQueue,
            listener
        )
    }

    private func removeDefaultInputDeviceListener() {
        guard let listener = defaultDeviceListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            engineQueue,
            listener
        )
        defaultDeviceListener = nil
    }

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
    }

    private static func isBluetoothDevice(_ deviceID: AudioDeviceID?) -> Bool {
        guard let deviceID else { return false }
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        guard status == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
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
        let accepted: [Float]
        if let maxSamples {
            accepted = Array(chunk.prefix(max(0, maxSamples - sampleCount)))
        } else {
            accepted = Array(chunk)
        }
        guard !accepted.isEmpty else { return ([], []) }
        sampleCount += accepted.count
        for sample in accepted { peak = max(peak, abs(sample)) }
        guard persistToDisk else { return (accepted, []) }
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

    package static func makeConverter(from inputFormat: AVAudioFormat, to targetFormat: AVAudioFormat) -> AVAudioConverter? {
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else { return nil }
        // VoiceProcessingIO on Bluetooth/AirPods exposes a multi-channel discrete layout (e.g. 3ch)
        // whose default AVAudioConverter channelMap is [-1] (silence) when converting to mono.
        if converter.channelMap.contains(where: { $0.intValue < 0 }) {
            converter.channelMap = [0]
            Log.audio.info("remapped discrete \(inputFormat.channelCount, privacy: .public)ch input to channel 0")
        }
        return converter
    }

    private func process(_ buffer: AVAudioPCMBuffer, onSamples: (@Sendable ([Float]) -> Void)?) {
        guard buffer.format.sampleRate > 0 else { return }
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * (Self.sampleRate / buffer.format.sampleRate))) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

        var error: NSError?
        let ok: Bool = converterLock.withLock {
            if converter == nil || converter?.inputFormat != buffer.format {
                converter = Self.makeConverter(from: buffer.format, to: targetFormat)
            }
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
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let (accepted, toFlush, shouldPublishLevel) = lock.withLock { () -> ([Float], [Float], Bool) in
            let (acc, flush) = appendLocked(chunk, forceFlush: false)
            let publish = nowNs &- lastLevelPublishUptimeNs >= Self.levelPublishIntervalNs
            if publish { lastLevelPublishUptimeNs = nowNs }
            return (acc, flush, publish)
        }
        if !toFlush.isEmpty { enqueueDiskWrite(toFlush) }
        if !accepted.isEmpty { onSamples?(accepted) }
        if shouldPublishLevel {
            let rms = sqrt(chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count))
            let scaled = min(1, rms * 12)
            DispatchQueue.main.async { self.level = scaled }
        }
    }
}
