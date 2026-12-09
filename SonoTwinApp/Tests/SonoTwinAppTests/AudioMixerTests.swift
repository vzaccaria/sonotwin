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

    @Test
    func aResumingSourceLinesUpWithThePresent() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioMixerTests-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try WAVWriter(outputPath: url)
        let mixer = AudioMixer(writer: writer, maxLagSeconds: 1)

        // 0-1 s both; 1-4 s system only (the headset went away); 4-5 s both again, with the
        // system silent and the microphone loud, so the returning audio is recognizable. The
        // system callback of each 100 ms runs first, as it may in the app.
        let block = 4_800
        for index in 0..<10 {
            mixer.addSystemAudio(try tone(seconds: 0.1, level: 0.1), startFrame: index * block)
            mixer.addMicAudio(try tone(seconds: 0.1, level: 0.1), startFrame: index * block)
        }
        for index in 10..<40 {
            mixer.addSystemAudio(try tone(seconds: 0.1, level: 0.1), startFrame: index * block)
        }
        for index in 40..<50 {
            mixer.addSystemAudio(try tone(seconds: 0.1, level: 0), startFrame: index * block)
            mixer.addMicAudio(try tone(seconds: 0.1, level: 0.4), startFrame: index * block)
        }
        mixer.flush()
        try writer.finalize()

        // Mixed sample = 0.5 * system + 0.5 * microphone, aligned at the 4 s boundary.
        #expect(abs(try mixedLevel(in: url, atSeconds: 3.99) - 0.05) < 0.005)
        #expect(abs(try mixedLevel(in: url, atSeconds: 4.01) - 0.2) < 0.005)
        #expect(abs(try mixedLevel(in: url, atSeconds: 4.99) - 0.2) < 0.005)
        #expect(abs(try audioSeconds(in: url, finalizing: nil) - 5) < 0.001)
    }

    @Test
    func sourcesThatStartAtDifferentMomentsShareTheCaptureClock() throws {
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try WAVWriter(outputPath: url)
        let mixer = AudioMixer(writer: writer, maxLagSeconds: 1)

        // The microphone's first sample is captured 300 ms after the system's.
        for index in 0..<20 {
            mixer.addSystemAudio(try tone(seconds: 0.1, level: 0.1), startFrame: index * 4_800)
            if index >= 3 {
                mixer.addMicAudio(try tone(seconds: 0.1, level: 0.4), startFrame: index * 4_800)
            }
        }
        mixer.flush()
        try writer.finalize()

        #expect(abs(try mixedLevel(in: url, atSeconds: 0.29) - 0.05) < 0.005)
        #expect(abs(try mixedLevel(in: url, atSeconds: 0.31) - 0.25) < 0.005)
        #expect(abs(try audioSeconds(in: url, finalizing: nil) - 2) < 0.001)
    }

    @Test
    func returningAudioOlderThanTheWrittenSilenceDropsOnlyTheOverlap() throws {
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try WAVWriter(outputPath: url)
        let mixer = AudioMixer(writer: writer, maxLagSeconds: 1)

        for index in 0..<10 {
            mixer.addSystemAudio(try tone(seconds: 0.1, level: 0.1), startFrame: index * 4_800)
            mixer.addMicAudio(try tone(seconds: 0.1, level: 0.1), startFrame: index * 4_800)
        }
        for index in 10..<40 {
            mixer.addSystemAudio(try tone(seconds: 0.1, level: 0.1), startFrame: index * 4_800)
        }
        // The microphone's queue resumes with audio from 3.6 s, older than the silence already
        // written for it up to 3.75 s.
        for index in 36..<50 {
            mixer.addMicAudio(try tone(seconds: 0.1, level: 0.4), startFrame: index * 4_800)
            if index >= 40 {
                mixer.addSystemAudio(try tone(seconds: 0.1, level: 0.1), startFrame: index * 4_800)
            }
        }
        mixer.flush()
        try writer.finalize()

        #expect(abs(try mixedLevel(in: url, atSeconds: 3.7) - 0.05) < 0.005)
        #expect(abs(try mixedLevel(in: url, atSeconds: 3.8) - 0.25) < 0.005)
        #expect(abs(try mixedLevel(in: url, atSeconds: 4.9) - 0.25) < 0.005)
        #expect(abs(try audioSeconds(in: url, finalizing: nil) - 5) < 0.001)
    }

    @Test
    func aLongOutageOfBothSourcesIsFilledOnTheClock() throws {
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try WAVWriter(outputPath: url)
        let mixer = AudioMixer(writer: writer, maxLagSeconds: 1)

        for index in 0..<10 {
            mixer.addSystemAudio(try tone(seconds: 0.1, level: 0.1), startFrame: index * 4_800)
            mixer.addMicAudio(try tone(seconds: 0.1, level: 0.1), startFrame: index * 4_800)
        }
        // Both sources stop for two minutes; the microphone comes back first, then the system.
        for index in 1_210..<1_220 {
            mixer.addMicAudio(try tone(seconds: 0.1, level: 0.4), startFrame: index * 4_800)
        }
        for index in 1_220..<1_230 {
            mixer.addMicAudio(try tone(seconds: 0.1, level: 0.4), startFrame: index * 4_800)
            mixer.addSystemAudio(try tone(seconds: 0.1, level: 0.1), startFrame: index * 4_800)
        }
        mixer.flush()
        try writer.finalize()

        #expect(abs(try mixedLevel(in: url, atSeconds: 60) - 0) < 0.005)
        #expect(abs(try mixedLevel(in: url, atSeconds: 121.5) - 0.2) < 0.005)
        #expect(abs(try mixedLevel(in: url, atSeconds: 122.5) - 0.25) < 0.005)
        #expect(abs(try audioSeconds(in: url, finalizing: nil) - 123) < 0.001)
    }

    private func temporaryWAV() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioMixerTests-\(UUID().uuidString).wav")
    }

    private func tone(seconds: Double, level: Float = 0.1) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let frames = AVAudioFrameCount(seconds * 48_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0..<2 {
            for frame in 0..<Int(frames) {
                buffer.floatChannelData![channel][frame] = level
            }
        }
        return buffer
    }

    /// Left-channel sample of the WAV at `seconds`, as a fraction of full scale.
    private func mixedLevel(in url: URL, atSeconds seconds: Double) throws -> Double {
        let data = try Data(contentsOf: url)
        let offset = 44 + Int(seconds * 48_000) * 4
        let sample = data[offset..<offset + 2].withUnsafeBytes {
            Int16(littleEndian: $0.loadUnaligned(as: Int16.self))
        }
        return Double(sample) / Double(Int16.max)
    }

    /// Seconds of 48 kHz stereo PCM16 written so far, from the file size (header is 44 bytes).
    private func audioSeconds(in url: URL, finalizing writer: WAVWriter?) throws -> Double {
        try writer?.finalize()
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
        return Double(size - 44) / Double(48_000 * 2 * 2)
    }
}
