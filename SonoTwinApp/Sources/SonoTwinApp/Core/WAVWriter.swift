import Foundation
import AVFoundation

// MARK: - WAVWriter
// Writes audio data to a WAV file.
//
// WAV is a simple, uncompressed audio format:
// - 44-byte header describing the audio format
// - Raw PCM audio data
// - Header fields updated at the end with actual data size
//
// WAV File Structure:
// ┌────────────────────────────────────┐
// │ RIFF Header (12 bytes)             │
// │   "RIFF" + file size + "WAVE"      │
// ├────────────────────────────────────┤
// │ fmt Subchunk (24 bytes)            │
// │   Audio format, channels, rate...  │
// ├────────────────────────────────────┤
// │ data Subchunk Header (8 bytes)     │
// │   "data" + data size               │
// ├────────────────────────────────────┤
// │ Audio Data (variable)              │
// │   Raw PCM samples                  │
// └────────────────────────────────────┘
//
// @unchecked Sendable: File writes are protected by NSLock.

final class WAVWriter: @unchecked Sendable {

    // MARK: - Properties

    private let fileHandle: FileHandle
    private let filePath: URL

    /// Running count of audio bytes written (excludes header).
    private var dataSize: UInt64 = 0
    /// `dataSize` when the header last recorded it.
    private var headerDataSize: UInt64 = 0

    /// Audio format parameters.
    private let sampleRate: UInt32
    private let channels: UInt16
    private let bitsPerSample: UInt16

    /// RIFF sizes are 32-bit: the data chunk can hold at most this many bytes (about 6.2 h at
    /// 48 kHz stereo PCM16).
    private let maxDataBytes: UInt64
    /// The header is rewritten after this many new bytes (10 s at 48 kHz stereo PCM16), so a
    /// crash leaves a playable file missing at most that much.
    private let headerUpdateBytes: UInt64

    /// First write failure; later writes are dropped so the file stays consistent.
    private(set) var failure: String?

    enum WriterError: Error, LocalizedError {
        case outputExists(String)
        case sizeLimitReached

        var errorDescription: String? {
            switch self {
            case .outputExists(let path):
                return "Output file already exists: \(path)"
            case .sizeLimitReached:
                return "The WAV file reached its 4 GiB size limit; recording stopped"
            }
        }
    }

    /// Thread safety for writes.
    private let lock = NSLock()

    // MARK: - Initialization

    /// Create a WAV file and write the header.
    /// - Parameters:
    ///   - outputPath: Where to create the file
    ///   - sampleRate: Samples per second (e.g., 48000)
    ///   - channels: Number of channels (1 = mono, 2 = stereo)
    ///   - bitsPerSample: Bits per sample (typically 16)
    init(
        outputPath: URL,
        sampleRate: UInt32 = 48000,
        channels: UInt16 = 2,
        bitsPerSample: UInt16 = 16,
        maxDataBytes: UInt64 = UInt64(UInt32.max) - 36,
        headerUpdateBytes: UInt64 = 1_920_000
    ) throws {
        self.filePath = outputPath
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitsPerSample = bitsPerSample
        self.maxDataBytes = maxDataBytes
        self.headerUpdateBytes = headerUpdateBytes

        // Never truncate an existing recording: create the file exclusively.
        let descriptor = open(outputPath.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard descriptor >= 0 else {
            if errno == EEXIST {
                throw WriterError.outputExists(outputPath.path)
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        self.fileHandle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try writeHeader()
    }

    // MARK: - Header Writing

    /// Write the WAV header with placeholder size values.
    /// finalize() updates these with actual sizes.
    private func writeHeader() throws {
        var header = Data()

        // MARK: RIFF Header
        // "RIFF" magic bytes identify this as a RIFF file.
        header.append(contentsOf: "RIFF".utf8)
        // File size minus 8 (placeholder, updated in finalize).
        header.append(contentsOf: withUnsafeBytes(of: UInt32(0).littleEndian) { Array($0) })
        // "WAVE" identifies this RIFF file as audio.
        header.append(contentsOf: "WAVE".utf8)

        // MARK: fmt Subchunk
        // Describes the audio format.
        header.append(contentsOf: "fmt ".utf8)
        // Subchunk size (16 bytes for PCM).
        header.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        // Audio format (1 = PCM, uncompressed).
        header.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        // Number of channels.
        header.append(contentsOf: withUnsafeBytes(of: channels.littleEndian) { Array($0) })
        // Sample rate.
        header.append(contentsOf: withUnsafeBytes(of: sampleRate.littleEndian) { Array($0) })

        // Byte rate = sampleRate * channels * bitsPerSample / 8
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample) / 8
        header.append(contentsOf: withUnsafeBytes(of: byteRate.littleEndian) { Array($0) })

        // Block align = channels * bitsPerSample / 8
        // This is the size of one "frame" (one sample from each channel).
        let blockAlign = channels * bitsPerSample / 8
        header.append(contentsOf: withUnsafeBytes(of: blockAlign.littleEndian) { Array($0) })

        // Bits per sample.
        header.append(contentsOf: withUnsafeBytes(of: bitsPerSample.littleEndian) { Array($0) })

        // MARK: data Subchunk
        header.append(contentsOf: "data".utf8)
        // Data size (placeholder, updated in finalize).
        header.append(contentsOf: withUnsafeBytes(of: UInt32(0).littleEndian) { Array($0) })

        try fileHandle.write(contentsOf: header)
    }

    // MARK: - Writing Audio Data

    /// Append raw audio bytes to the file. A failure is kept in `failure` and stops writing.
    func appendSamples(_ samples: Data) {
        try? appendSamplesThrowing(samples)
    }

    func appendSamplesThrowing(_ samples: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        guard failure == nil else { return }

        do {
            guard dataSize + UInt64(samples.count) <= maxDataBytes else {
                throw WriterError.sizeLimitReached
            }
            try fileHandle.write(contentsOf: samples)
            dataSize += UInt64(samples.count)
            if dataSize - headerDataSize >= headerUpdateBytes {
                try writeSizes()
                // Durable on disk, so a power loss also leaves a playable file.
                try fileHandle.synchronize()
                try fileHandle.seekToEnd()
            }
        } catch {
            failure = error.localizedDescription
            throw error
        }
    }

    /// Convert a non-interleaved Float32 buffer to interleaved PCM16.
    static func pcm16Data(from buffer: AVAudioPCMBuffer) -> Data? {
        guard let floatData = buffer.floatChannelData else { return nil }

        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        var int16Data = Data(count: frameCount * channelCount * MemoryLayout<Int16>.size)

        int16Data.withUnsafeMutableBytes { rawBuffer in
            let output = rawBuffer.bindMemory(to: Int16.self)
            for frame in 0..<frameCount {
                for channel in 0..<channelCount {
                    let sample = floatData[channel][frame]
                    let clampedSample = max(-1.0, min(1.0, sample))
                    output[frame * channelCount + channel] =
                        Int16(clampedSample * Float(Int16.max)).littleEndian
                }
            }
        }

        return int16Data
    }

    /// Convert AVAudioPCMBuffer to PCM16 and append.
    func appendSamples(_ buffer: AVAudioPCMBuffer) {
        guard let samples = Self.pcm16Data(from: buffer) else { return }
        appendSamples(samples)
    }

    // MARK: - Finalization

    /// Update header with actual sizes and close the file.
    /// MUST be called when recording ends!
    func finalize() throws {
        lock.lock()
        defer { lock.unlock() }

        try writeSizes()
        try fileHandle.synchronize()
        try fileHandle.close()
    }

    /// Writes the RIFF size (offset 4: data size + 36) and data size (offset 40) for the bytes
    /// written so far. Leaves the file position at offset 44.
    private func writeSizes() throws {
        let size = UInt32(dataSize)
        try fileHandle.seek(toOffset: 4)
        try fileHandle.write(contentsOf: withUnsafeBytes(of: (size + 36).littleEndian) { Data($0) })
        try fileHandle.seek(toOffset: 40)
        try fileHandle.write(contentsOf: withUnsafeBytes(of: size.littleEndian) { Data($0) })
        headerDataSize = dataSize
    }
}
