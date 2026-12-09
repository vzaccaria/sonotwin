import AVFoundation
import Foundation
import Testing
@testable import SonoTwinApp

@Suite
struct AudioMixerTests {
    @Test
    func keepsWritingWhenOneSourceStopsDelivering() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioMixerTests-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try WAVWriter(outputPath: url)
        let mixer = AudioMixer(writer: writer, maxLagSeconds: 1)

        // Both sources for 1 s, then only the system for 4 s (the microphone went away).
        for _ in 0..<10 {
            mixer.addSystemAudio(try tone(seconds: 0.1))
            mixer.addMicAudio(try tone(seconds: 0.1))
        }
        for _ in 0..<40 {
            mixer.addSystemAudio(try tone(seconds: 0.1))
        }

        // Before stop, all but the last second is already on disk.
        let writtenBeforeStop = try audioSeconds(in: url, finalizing: nil)
        #expect(writtenBeforeStop >= 3.9)

        mixer.flush()
        let total = try audioSeconds(in: url, finalizing: writer)
        #expect(abs(total - 5) < 0.05)
    }

    @Test
    func mixesBothSourcesWithoutPaddingWhileBothDeliver() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioMixerTests-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try WAVWriter(outputPath: url)
        let mixer = AudioMixer(writer: writer, maxLagSeconds: 1)

        // The microphone delivers in bursts up to 0.5 s late: within the allowed lag.
        for _ in 0..<5 {
            for _ in 0..<5 { mixer.addSystemAudio(try tone(seconds: 0.1)) }
            for _ in 0..<5 { mixer.addMicAudio(try tone(seconds: 0.1)) }
        }
        mixer.flush()

        #expect(abs(try audioSeconds(in: url, finalizing: writer) - 2.5) < 0.05)
    }

    private func tone(seconds: Double) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let frames = AVAudioFrameCount(seconds * 48_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0..<2 {
            for frame in 0..<Int(frames) {
                buffer.floatChannelData![channel][frame] = 0.1
            }
        }
        return buffer
    }

    /// Seconds of 48 kHz stereo PCM16 written so far, from the file size (header is 44 bytes).
    private func audioSeconds(in url: URL, finalizing writer: WAVWriter?) throws -> Double {
        try writer?.finalize()
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
        return Double(size - 44) / Double(48_000 * 2 * 2)
    }
}
