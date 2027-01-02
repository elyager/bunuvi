import AVFoundation
@testable import SpeechCore
import XCTest

final class AudioRecorderTests: XCTestCase {
    func testMakeConverterRemapsDiscreteMultiChannelVoiceProcessingFormatToChannel0() throws {
        let targetFormat = try XCTUnwrap(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: AudioRecorder.sampleRate,
                channels: 1,
                interleaved: false
            )
        )
        let discrete3Layout = try XCTUnwrap(
            AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3)
        )
        let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            interleaved: false,
            channelLayout: discrete3Layout
        )

        let converter = try XCTUnwrap(AudioRecorder.makeConverter(from: inputFormat, to: targetFormat))
        XCTAssertEqual(converter.channelMap, [0])

        let inputBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 480))
        inputBuffer.frameLength = 480
        let channels = try XCTUnwrap(inputBuffer.floatChannelData)
        for i in 0..<480 {
            channels[0][i] = 0.5
            channels[1][i] = 0
            channels[2][i] = 0
        }

        let outputBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 350))
        var error: NSError?
        var consumed = false
        converter.convert(to: outputBuffer, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return inputBuffer
        }

        XCTAssertNil(error)
        XCTAssertGreaterThan(outputBuffer.frameLength, 0)
        let outChannel = try XCTUnwrap(outputBuffer.floatChannelData)[0]
        let peak = UnsafeBufferPointer(start: outChannel, count: Int(outputBuffer.frameLength))
            .reduce(Float(0)) { max($0, abs($1)) }
        XCTAssertGreaterThan(peak, 0.25, "Expected non-silent mono audio from channel 0")
    }

    func testEffectiveVoiceIsolationDisablesVoiceProcessingOnBluetoothInput() {
        XCTAssertTrue(AudioRecorder.effectiveVoiceIsolation(requested: true, isBluetooth: false))
        XCTAssertFalse(AudioRecorder.effectiveVoiceIsolation(requested: true, isBluetooth: true))
        XCTAssertFalse(AudioRecorder.effectiveVoiceIsolation(requested: false, isBluetooth: false))
        XCTAssertFalse(AudioRecorder.effectiveVoiceIsolation(requested: false, isBluetooth: true))
    }

    func testShouldKeepEngineWarmSkipsVoiceIsolationAndBluetooth() {
        XCTAssertTrue(AudioRecorder.shouldKeepEngineWarm(voiceIsolation: false, isBluetooth: false))
        XCTAssertFalse(AudioRecorder.shouldKeepEngineWarm(voiceIsolation: true, isBluetooth: false))
        XCTAssertFalse(AudioRecorder.shouldKeepEngineWarm(voiceIsolation: false, isBluetooth: true))
        XCTAssertFalse(AudioRecorder.shouldKeepEngineWarm(voiceIsolation: true, isBluetooth: true))
    }
}
