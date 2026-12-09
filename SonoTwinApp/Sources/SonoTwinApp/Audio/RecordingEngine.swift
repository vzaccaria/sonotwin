import Foundation
import AVFoundation

// MARK: - Recording Engine
// Orchestrates the audio capture, mixing, and writing pipeline.
//
// This class coordinates multiple components:
// - SystemAudioCapture: Gets audio from apps (via ScreenCaptureKit)
// - MicrophoneCapture: Gets audio from the microphone
// - AudioMixer: Combines two audio streams into one
// - WAVWriter: Writes audio data to a .wav file
// - LevelMeter: Calculates audio levels for VU meters
//
// Using 'actor' provides automatic thread safety for all properties.
// Swift ensures only one task can access actor state at a time,
// eliminating the need for manual locking (NSLock).

actor RecordingEngine {

    // MARK: - Audio Pipeline Components
    // These are optional because they're created when recording starts
    // and destroyed when recording stops.

    private var systemCapture: SystemAudioCapture?
    private var micCapture: MicrophoneCapture?
    private var mixer: AudioMixer?
    private var writer: WAVWriter?
    private var sourceTranscriptionPipelines: SourceTranscriptionPipelines?

    // MARK: - Level Meters
    // One for each audio source. These calculate RMS/peak for VU meters.

    private let systemMeter = LevelMeter()
    private let micMeter = LevelMeter()

    // MARK: - State
    private var isRecording = false
    private var levelUpdateCallback: (@Sendable (Float, Float, Float, Float) -> Void)?
    private var recordingStartUptimeNanoseconds: UInt64?

    private var recordingSystemAudio = false
    private var recordingMicrophone = false
    /// Set across the awaits of `startRecording`, so a second start cannot interleave.
    private var isStarting = false

    /// Uptime of the last buffer from each source; a source silent for `stallNanoseconds`
    /// while recording is reported as stalled (device gone, stream stopped).
    private var lastDeliveryNanoseconds: [TranscriptionSource: UInt64] = [:]
    private var stalledSources: Set<TranscriptionSource> = []
    private var stallCallback: (@Sendable (Set<TranscriptionSource>) -> Void)?
    private static let stallNanoseconds: UInt64 = 2_000_000_000
    private var writeFailureCallback: (@Sendable (String) -> Void)?
    private var writeFailureReported = false

    /// A capture buffer with the uptime at which its callback ran.
    private struct CapturedBuffer: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        let capturedAtNanoseconds: UInt64
    }

    /// One ordered feed per source; `tearDown` drains them before finalizing the WAV.
    private var feeds: [AsyncStream<CapturedBuffer>.Continuation] = []
    private var feedConsumers: [Task<Void, Never>] = []

    enum EngineError: Error, LocalizedError {
        case alreadyStarted

        var errorDescription: String? {
            "A recording is already starting or running"
        }
    }

    // MARK: - Configuration

    /// Set callback for level updates (called at ~30fps).
    /// Parameters are: systemRMS, systemPeak, micRMS, micPeak (all 0.0-1.0).
    /// The callback must be @Sendable since it's called from actor context.
    func setLevelUpdateCallback(_ callback: @escaping @Sendable (Float, Float, Float, Float) -> Void) {
        self.levelUpdateCallback = callback
    }

    /// Called on the main actor whenever the set of stalled sources changes.
    func setStallCallback(_ callback: @escaping @Sendable (Set<TranscriptionSource>) -> Void) {
        self.stallCallback = callback
    }

    /// Called on the main actor once if the WAV cannot be written (disk full, volume gone,
    /// size limit); writing has stopped at that point.
    func setWriteFailureCallback(_ callback: @escaping @Sendable (String) -> Void) {
        self.writeFailureCallback = callback
    }

    // MARK: - Recording Control

    /// Start recording with specified sources.
    /// - Parameters:
    ///   - outputPath: Where to save the .wav file
    ///   - recordSystemAudio: Whether to capture system audio
    ///   - recordMicrophone: Whether to capture microphone
    ///   - microphoneDeviceID: Input device to capture (nil = system default)
    /// - Returns: Name of the microphone actually captured, nil when not recording it
    @discardableResult
    func startRecording(
        to outputPath: URL,
        recordSystemAudio: Bool,
        recordMicrophone: Bool,
        microphoneDeviceID: String?,
        transcriptionPipelines: SourceTranscriptionPipelines?
    ) async throws -> String? {
        guard !isRecording, !isStarting else { throw EngineError.alreadyStarted }
        isStarting = true
        defer { isStarting = false }

        do {
            return try await startSources(
                to: outputPath,
                recordSystemAudio: recordSystemAudio,
                recordMicrophone: recordMicrophone,
                microphoneDeviceID: microphoneDeviceID,
                transcriptionPipelines: transcriptionPipelines
            )
        } catch {
            // A source that started before the failure must not keep capturing unseen. The
            // caller finishes the transcription pipelines. Delete the WAV only if this start
            // created it: the path may name something else that made the writer fail.
            let createdOutput = writer != nil
            await tearDown(finishPipelines: false)
            if createdOutput {
                try? FileManager.default.removeItem(at: outputPath)
            }
            throw error
        }
    }

    private func startSources(
        to outputPath: URL,
        recordSystemAudio: Bool,
        recordMicrophone: Bool,
        microphoneDeviceID: String?,
        transcriptionPipelines: SourceTranscriptionPipelines?
    ) async throws -> String? {

        let newWriter = try WAVWriter(outputPath: outputPath)
        self.writer = newWriter
        self.sourceTranscriptionPipelines = transcriptionPipelines
        self.recordingStartUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        self.recordingSystemAudio = recordSystemAudio
        self.recordingMicrophone = recordMicrophone

        // MARK: Setup Audio Pipeline
        // The pipeline depends on which sources are selected.
        let needsMixing = recordSystemAudio && recordMicrophone
        var microphoneName: String?

        if needsMixing {
            // Create a mixer to combine both streams.
            self.mixer = AudioMixer(writer: newWriter)
        }
        if recordSystemAudio {
            let sysCapture = SystemAudioCapture()
            sysCapture.onSamples = makeFeed(.system, mixing: needsMixing)
            self.systemCapture = sysCapture
        }
        if recordMicrophone {
            let micCap = MicrophoneCapture(deviceID: microphoneDeviceID)
            micCap.onSamples = makeFeed(.microphone, mixing: needsMixing)
            self.micCapture = micCap
        }
        if let systemCapture {
            try await systemCapture.start()
        }
        if let micCapture {
            microphoneName = try micCapture.start()
        }

        isRecording = true

        // MARK: Start Level Updates
        // Start a detached task that periodically sends level updates.
        Task { [weak self] in
            await self?.levelUpdateLoop()
        }
        return microphoneName
    }

    /// Stop recording and finalize output file.
    /// - Returns: Why the WAV is incomplete (a write failure, including one while draining or
    ///   finalizing), or nil when it was written in full.
    @discardableResult
    func stopRecording() async -> String? {
        guard isRecording else { return nil }

        // Mark as not recording first to stop the level update loop.
        isRecording = false
        return await tearDown(finishPipelines: true)
    }

    /// Stops every started capture, flushes and finalizes the WAV and resets session state.
    /// Returns the WAV's write or finalize failure, if any.
    @discardableResult
    private func tearDown(finishPipelines: Bool) async -> String? {
        // Stop captures.
        if let sysCapture = systemCapture {
            await sysCapture.stop()
        }
        micCapture?.stop()

        // Let every buffer already captured reach the mixer and writer before finalizing.
        for feed in feeds {
            feed.finish()
        }
        for consumer in feedConsumers {
            await consumer.value
        }
        feeds.removeAll()
        feedConsumers.removeAll()

        // Flush any remaining buffered audio.
        // This is critical - without it, the last samples are lost!
        mixer?.flush()

        // Finalize the WAV file (updates header with actual size).
        var failure = writer?.failure
        do {
            try writer?.finalize()
        } catch {
            failure = failure ?? error.localizedDescription
        }

        if finishPipelines, let sourceTranscriptionPipelines {
            do {
                try await sourceTranscriptionPipelines.finish()
            } catch {
                print("Error finalizing transcription chunks: \(error)")
            }
        }

        // Reset state for next recording.
        systemCapture = nil
        micCapture = nil
        mixer = nil
        writer = nil
        sourceTranscriptionPipelines = nil
        recordingSystemAudio = false
        recordingMicrophone = false
        recordingStartUptimeNanoseconds = nil
        lastDeliveryNanoseconds.removeAll()
        writeFailureReported = false
        if !stalledSources.isEmpty {
            stalledSources.removeAll()
            if let stallCallback {
                await MainActor.run { stallCallback([]) }
            }
        }

        // Reset meters to zero.
        systemMeter.reset()
        micMeter.reset()
        return failure
    }

    // MARK: - Audio Sample Handlers

    /// Returns the capture callback for `source`. The capture thread only enqueues; a single
    /// consumer hands buffers to the actor in the order they were captured.
    private func makeFeed(
        _ source: TranscriptionSource,
        mixing: Bool
    ) -> (AVAudioPCMBuffer) -> Void {
        let (stream, continuation) = AsyncStream<CapturedBuffer>.makeStream(
            bufferingPolicy: .unbounded
        )
        feeds.append(continuation)
        feedConsumers.append(Task { [weak self] in
            for await captured in stream {
                guard let self else { return }
                switch source {
                case .system:
                    await self.handleSystemSamples(
                        captured.buffer,
                        mixing: mixing,
                        capturedAtNanoseconds: captured.capturedAtNanoseconds
                    )
                case .microphone:
                    await self.handleMicSamples(
                        captured.buffer,
                        mixing: mixing,
                        capturedAtNanoseconds: captured.capturedAtNanoseconds
                    )
                }
            }
        })
        return { buffer in
            continuation.yield(
                CapturedBuffer(
                    buffer: buffer,
                    capturedAtNanoseconds: DispatchTime.now().uptimeNanoseconds
                )
            )
        }
    }

    private func handleSystemSamples(
        _ buffer: AVAudioPCMBuffer,
        mixing: Bool,
        capturedAtNanoseconds: UInt64
    ) {
        lastDeliveryNanoseconds[.system] = capturedAtNanoseconds
        systemMeter.process(buffer)
        let transcriptionSamples = routeToTranscription(
            buffer,
            source: .system,
            capturedAtNanoseconds: capturedAtNanoseconds
        )

        if mixing {
            mixer?.addSystemAudio(
                buffer,
                startFrame: startFrame(of: buffer, capturedAtNanoseconds: capturedAtNanoseconds)
            )
        } else if let transcriptionSamples {
            writer?.appendSamples(transcriptionSamples)
        } else {
            writer?.appendSamples(buffer)
        }
    }

    private func handleMicSamples(
        _ buffer: AVAudioPCMBuffer,
        mixing: Bool,
        capturedAtNanoseconds: UInt64
    ) {
        lastDeliveryNanoseconds[.microphone] = capturedAtNanoseconds
        micMeter.process(buffer)
        let transcriptionSamples = routeToTranscription(
            buffer,
            source: .microphone,
            capturedAtNanoseconds: capturedAtNanoseconds
        )

        if mixing {
            mixer?.addMicAudio(
                buffer,
                startFrame: startFrame(of: buffer, capturedAtNanoseconds: capturedAtNanoseconds)
            )
        } else if let transcriptionSamples {
            writer?.appendSamples(transcriptionSamples)
        } else {
            writer?.appendSamples(buffer)
        }
    }

    /// Recording-timeline frame of the buffer's first sample, from its capture time.
    private func startFrame(of buffer: AVAudioPCMBuffer, capturedAtNanoseconds: UInt64) -> Int {
        let milliseconds = firstSampleMilliseconds(
            for: buffer,
            capturedAtNanoseconds: capturedAtNanoseconds
        )
        return Int(Double(milliseconds) * buffer.format.sampleRate / 1_000)
    }

    private func routeToTranscription(
        _ buffer: AVAudioPCMBuffer,
        source: TranscriptionSource,
        capturedAtNanoseconds: UInt64
    ) -> Data? {
        guard let pipelines = sourceTranscriptionPipelines,
              pipelines.contains(source),
              let samples = WAVWriter.pcm16Data(from: buffer) else {
            return nil
        }

        let firstSampleMilliseconds = firstSampleMilliseconds(
            for: buffer,
            capturedAtNanoseconds: capturedAtNanoseconds
        )
        _ = pipelines.append(
            samples,
            source: source,
            firstSampleMilliseconds: firstSampleMilliseconds
        )
        return samples
    }

    private func firstSampleMilliseconds(
        for buffer: AVAudioPCMBuffer,
        capturedAtNanoseconds: UInt64
    ) -> Int64 {
        guard let recordingStartUptimeNanoseconds,
              buffer.format.sampleRate > 0 else {
            return 0
        }

        let elapsedNanoseconds = capturedAtNanoseconds >= recordingStartUptimeNanoseconds
            ? capturedAtNanoseconds - recordingStartUptimeNanoseconds
            : 0
        let bufferNanoseconds = UInt64(
            Double(buffer.frameLength) * 1_000_000_000 / buffer.format.sampleRate
        )
        let firstSampleNanoseconds = elapsedNanoseconds > bufferNanoseconds
            ? elapsedNanoseconds - bufferNanoseconds
            : 0
        return Int64(firstSampleNanoseconds / 1_000_000)
    }

    // MARK: - Level Update Loop
    // Runs while recording, sending level updates at ~30fps.

    private func levelUpdateLoop() async {
        while isRecording {
            // Get current levels from meters.
            let sysRMS = recordingSystemAudio ? systemMeter.rmsLevel : 0
            let sysPeak = recordingSystemAudio ? systemMeter.peakLevel : 0
            let micRMS = recordingMicrophone ? micMeter.rmsLevel : 0
            let micPeak = recordingMicrophone ? micMeter.peakLevel : 0

            // Send to callback on main thread for UI updates.
            if let callback = levelUpdateCallback {
                await MainActor.run {
                    callback(sysRMS, sysPeak, micRMS, micPeak)
                }
            }
            await reportStalledSources()
            await reportWriteFailure()

            // Wait ~33ms (30fps). Use Task.sleep for async-friendly sleeping.
            try? await Task.sleep(nanoseconds: 33_000_000)
        }
    }

    /// Publishes the sources that delivered nothing for `stallNanoseconds`, counting from the
    /// recording start for a source that never delivered.
    private func reportStalledSources() async {
        guard let start = recordingStartUptimeNanoseconds else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        var stalled: Set<TranscriptionSource> = []
        for (source, recorded) in [
            (TranscriptionSource.system, recordingSystemAudio),
            (.microphone, recordingMicrophone)
        ] where recorded {
            let last = lastDeliveryNanoseconds[source] ?? start
            if now > last, now - last >= Self.stallNanoseconds {
                stalled.insert(source)
            }
        }
        guard stalled != stalledSources else { return }
        stalledSources = stalled
        if let stallCallback {
            let published = stalled
            await MainActor.run { stallCallback(published) }
        }
    }

    private func reportWriteFailure() async {
        guard !writeFailureReported, let failure = writer?.failure else { return }
        writeFailureReported = true
        if let writeFailureCallback {
            await MainActor.run { writeFailureCallback(failure) }
        }
    }
}
