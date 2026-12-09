import Foundation
import AVFoundation

protocol RecordingEngineProtocol: Actor {
    func startRecording(
        to outputURL: URL,
        recordSystemAudio: Bool,
        recordMicrophone: Bool,
        microphoneDeviceID: String?,
        transcriptionPipelines: SourceTranscriptionPipelines?
    ) async throws -> String?
    /// Returns why the WAV is incomplete, or nil when it was written in full.
    func stopRecording() async -> String?
}

extension RecordingEngine: RecordingEngineProtocol {}

protocol TranscriptionRuntimeProtocol: Actor {
    func checkServer(settings: TranscriptionRuntime.Settings) async throws
    func startSession(
        recordingURL: URL,
        sources: Set<TranscriptionSource>,
        settings: TranscriptionRuntime.Settings
    ) async throws -> SourceTranscriptionPipelines
    func recoverSession(
        bundleURL: URL,
        settings: TranscriptionRuntime.Settings?
    ) async throws -> TranscriptionRuntime.Snapshot
    func beginFinishingSession() -> TranscriptionRuntime.Snapshot
    func finishSession() async
    func cancelSession() async -> TranscriptionRuntime.Snapshot
    func discardSession() async -> TranscriptionRuntime.Snapshot
    func snapshot() -> TranscriptionRuntime.Snapshot
    func shutdown() async
}

extension TranscriptionRuntime: TranscriptionRuntimeProtocol {}

// MARK: - @Observable State Container
// @Observable is a macro (new in macOS 14/iOS 17) that makes a class
// automatically notify SwiftUI when its properties change.
// This replaces the older ObservableObject + @Published pattern.
//
// @MainActor ensures all access happens on the main thread,
// which is required for UI-related state. Without this, SwiftUI
// updates could happen on background threads and crash.

@Observable
@MainActor
final class RecordingState {
    private let userDefaults: UserDefaults
    static let activeTranscriptionBundlePathKey = "activeTranscriptionBundlePath"


    // MARK: - Recording Status
    // private(set) means: readable from outside, but only writable from inside this class.
    // This pattern exposes state for reading while controlling mutations.

    private(set) var isStopping = false
    /// True across the awaits of `startRecording`; a second start is refused meanwhile.
    private(set) var isStarting = false
    private(set) var isRecording = false
    private(set) var elapsedTime: TimeInterval = 0
    private(set) var outputPath: URL?
    /// Name of the microphone captured by the current recording.
    private(set) var activeMicrophoneName: String?
    /// Sources of the current recording that stopped delivering audio; the WAV continues with
    /// silence in their place.
    private(set) var stalledSources: Set<TranscriptionSource> = []
    /// Why the last recording's WAV stopped being written, if it did.
    private(set) var recordingError: String?

    enum StopReason: String, Codable, Sendable {
        /// Stop requested from the popover or the socket.
        case requested
        /// The `--duration` limit was reached.
        case duration
        /// The WAV could not be written (`recordingError` says why).
        case writeError
        /// SonoTwin was quitting.
        case quit
    }

    /// Why and when the last recording stopped; nil before the first one ends.
    private(set) var lastStop: (reason: StopReason, at: Date)?

    // MARK: - Audio Levels (0.0 to 1.0)
    // These are updated ~30 times per second by the RecordingEngine.
    // SwiftUI views observe these and automatically redraw when they change.

    private(set) var systemAudioLevel: Float = 0.0
    private(set) var microphoneLevel: Float = 0.0
    private(set) var systemAudioPeak: Float = 0.0
    private(set) var microphonePeak: Float = 0.0

    // MARK: - User Settings
    // These are read/write - the user can toggle them via the UI.
    // When the user changes these, any SwiftUI view using them updates automatically.

    var recordSystemAudio = true
    var recordMicrophone = true
    var duration: TimeInterval? = nil  // nil means "record until stopped"
    /// `AVCaptureDevice.uniqueID` of the chosen microphone; empty = system default.
    var microphoneDeviceID: String {
        didSet { userDefaults.set(microphoneDeviceID, forKey: "microphoneDeviceID") }
    }

    /// Microphone the next recording will capture: the chosen device if it is
    /// connected, otherwise the system default (the fallback `MicrophoneCapture` uses).
    var plannedMicrophoneName: String? {
        if !microphoneDeviceID.isEmpty,
           let device = MicrophoneCapture.availableDevices().first(where: { $0.id == microphoneDeviceID }) {
            return device.name
        }
        return MicrophoneCapture.systemDefaultDevice()?.name
    }

    var transcriptionEnabled: Bool {
        didSet { userDefaults.set(transcriptionEnabled, forKey: "transcriptionEnabled") }
    }
    /// whisper-server host: `host`, `host:port` or an `http://` URL (port defaults to 8178).
    var transcriptionHost: String {
        didSet { userDefaults.set(transcriptionHost, forKey: "transcriptionHost") }
    }
    var transcriptionLanguage: String {
        didSet { userDefaults.set(transcriptionLanguage, forKey: "transcriptionLanguage") }
    }
    private(set) var transcriptionSnapshot = TranscriptionRuntime.Snapshot.idle
    private(set) var transcriptionConfigurationError: String?

    // MARK: - Default Output Directory
    // Computed property - calculated fresh each time it's accessed.
    // Uses the user's Documents folder as the default save location.

    var defaultOutputDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    // MARK: - Internal References
    // These are implementation details, not exposed to the UI.

    private var recordingEngine: (any RecordingEngineProtocol)?
    private var elapsedTimer: Timer?
    private var transcriptionRuntime: (any TranscriptionRuntimeProtocol)?
    private var sessionTranscriptionActive = false
    private var startTime: Date?

    // MARK: - Permission Manager
    // The permission manager is also @Observable, so the UI can react
    // to permission state changes (e.g., show "Granted" when permission is given).

    let permissionManager = PermissionManager()

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        let defaults = userDefaults
        transcriptionEnabled = defaults.object(forKey: "transcriptionEnabled") as? Bool ?? false
        transcriptionHost = defaults.string(forKey: "transcriptionHost")
            ?? ProcessInfo.processInfo.environment["SONOTWIN_TRANSCRIPTION_HOST"]
            ?? ""
        transcriptionLanguage = defaults.string(forKey: "transcriptionLanguage") ?? "auto"
        microphoneDeviceID = defaults.string(forKey: "microphoneDeviceID") ?? ""
    }

    // MARK: - Methods

    /// Called by AppDelegate to inject the recording engine dependency.
    /// This pattern (dependency injection) makes testing easier.
    func setRecordingEngine(_ engine: any RecordingEngineProtocol) {
        recordingEngine = engine
    }

    func setTranscriptionRuntime(_ runtime: any TranscriptionRuntimeProtocol) {
        transcriptionRuntime = runtime
    }

    func updateTranscriptionStatus(_ snapshot: TranscriptionRuntime.Snapshot) {
        transcriptionSnapshot = snapshot
        // Neither a complete nor a cancelled session is resumed on the next launch. Snapshots
        // reach the main actor out of order, so clear the pointer only for its own session.
        if snapshot.state == .complete || snapshot.state == .cancelled,
           let bundlePath = snapshot.bundleURL?.path,
           userDefaults.string(forKey: Self.activeTranscriptionBundlePathKey) == bundlePath {
            userDefaults.removeObject(forKey: Self.activeTranscriptionBundlePathKey)
        }
    }

    func recoverTranscriptionSession() async {
        guard !isRecording,
              let bundlePath = userDefaults.string(
                forKey: Self.activeTranscriptionBundlePathKey
              ),
              !bundlePath.isEmpty else {
            return
        }
        let bundleURL = URL(fileURLWithPath: bundlePath)
        guard FileManager.default.fileExists(atPath: bundleURL.path) else {
            userDefaults.removeObject(forKey: Self.activeTranscriptionBundlePathKey)
            return
        }
        guard let transcriptionRuntime else { return }

        do {
            transcriptionConfigurationError = nil
            let snapshot = try await transcriptionRuntime.recoverSession(
                bundleURL: bundleURL,
                // The session recorded its own host and language; the current settings only
                // stand in for an older session that did not.
                settings: try? transcriptionSettings()
            )
            updateTranscriptionStatus(snapshot)
        } catch {
            transcriptionConfigurationError = error.localizedDescription
        }
    }

    func checkTranscriptionServer() async {
        guard !isRecording, !canCancelTranscription, let runtime = transcriptionRuntime else { return }
        do {
            transcriptionConfigurationError = nil
            try await runtime.checkServer(settings: try transcriptionSettings())
        } catch {
            transcriptionConfigurationError = error.localizedDescription
        }
    }

    /// Start recording to the given path, or auto-generate a timestamped filename.
    /// 'async throws' means this function is asynchronous and can fail with an error.
    func startRecording(outputPath: URL? = nil) async throws {
        // Guard statement: exit early if condition is false.
        // This is cleaner than nested if statements.
        guard !isRecording, !isStopping else { return }
        guard !isStarting else { throw RecordingEngine.EngineError.alreadyStarted }
        guard !isTestingCapture else { throw Self.captureTestInProgress }
        isStarting = true
        recordingError = nil
        defer { isStarting = false }
        guard let engine = recordingEngine else {
            throw NSError(domain: "RecordingState", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Recording engine not initialized"])
        }
        // Between recordings, a session still active, lagging, reconnecting or draining is the
        // previous one finishing.
        guard !transcriptionEnabled || !canCancelTranscription else {
            throw TranscriptionConfigurationError.sessionDraining
        }

        // Use provided path or generate one with a timestamp.
        let path = outputPath ?? generateOutputPath()
        self.outputPath = path

        var transcriptionPipelines: SourceTranscriptionPipelines?
        var newBundleURL: URL?
        if transcriptionEnabled, let runtime = transcriptionRuntime {
            do {
                transcriptionConfigurationError = nil
                var sources: Set<TranscriptionSource> = []
                if recordSystemAudio { sources.insert(.system) }
                if recordMicrophone { sources.insert(.microphone) }
                transcriptionPipelines = try await runtime.startSession(
                    recordingURL: path,
                    sources: sources,
                    settings: try transcriptionSettings()
                )
                sessionTranscriptionActive = true
                newBundleURL = await runtime.snapshot().bundleURL
            } catch let error as TranscriptionRuntime.RuntimeError
                where error == .sessionAlreadyActive {
                transcriptionConfigurationError =
                    TranscriptionConfigurationError.sessionDraining.localizedDescription
                sessionTranscriptionActive = false
                throw TranscriptionConfigurationError.sessionDraining
            } catch {
                transcriptionConfigurationError = error.localizedDescription
                sessionTranscriptionActive = false
            }
        }

        do {
            activeMicrophoneName = try await engine.startRecording(
                to: path,
                recordSystemAudio: recordSystemAudio,
                recordMicrophone: recordMicrophone,
                microphoneDeviceID: microphoneDeviceID.isEmpty ? nil : microphoneDeviceID,
                transcriptionPipelines: transcriptionPipelines
            )
        } catch {
            // Nothing was recorded: drop the new session entirely and leave the previous
            // unfinished one, if any, resumable.
            if let transcriptionPipelines {
                try? await transcriptionPipelines.finish()
                if let transcriptionRuntime {
                    updateTranscriptionStatus(await transcriptionRuntime.discardSession())
                }
                sessionTranscriptionActive = false
                if let newBundleURL {
                    try? FileManager.default.removeItem(at: newBundleURL)
                }
            }
            throw error
        }

        if let newBundleURL {
            // Only one session is resumed at launch. An unfinished one the new session replaces
            // is abandoned, so its chunks do not stay on disk unused.
            if let previous = userDefaults.string(forKey: Self.activeTranscriptionBundlePathKey),
               previous != newBundleURL.path {
                try? await TranscriptSessionStore.abandonUnfinished(
                    bundleURL: URL(fileURLWithPath: previous)
                )
            }
            userDefaults.set(newBundleURL.path, forKey: Self.activeTranscriptionBundlePathKey)
        }

        isRecording = true
        startTime = Date()
        elapsedTime = 0

        // Start a timer that fires every 0.1 seconds to update elapsed time.
        // [weak self] prevents a retain cycle - the timer doesn't keep this object alive.
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            // Must dispatch to MainActor since timer callbacks are on the main thread
            // but our @MainActor isolation requires explicit Task for safety.
            Task { @MainActor in
                self?.updateElapsedTime()
            }
        }
    }

    /// The setup's test is running: no recording may start until it has finished.
    private(set) var isTestingCapture = false

    private static let captureTestInProgress = NSError(
        domain: "RecordingState", code: 2,
        userInfo: [NSLocalizedDescriptionKey: "The setup test recording is in progress"]
    )

    /// Records both sources for `seconds` to a temporary file that is then deleted, and returns
    /// the loudest peak each one reached (meter scale 0...1). It is not a recording: it uses no
    /// settings, starts no transcript and leaves the last recording's status alone. Starting a
    /// recording is refused until it ends.
    func runCaptureTest(seconds: Int) async throws -> (system: Float, microphone: Float) {
        guard canStartRecording, !isTestingCapture else { throw Self.captureTestInProgress }
        guard let engine = recordingEngine else {
            throw NSError(domain: "RecordingState", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Recording engine not initialized"])
        }
        isTestingCapture = true
        defer { isTestingCapture = false }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonotwin-setup-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await engine.startRecording(
            to: url,
            recordSystemAudio: true,
            recordMicrophone: true,
            microphoneDeviceID: microphoneDeviceID.isEmpty ? nil : microphoneDeviceID,
            transcriptionPipelines: nil
        )
        var system: Float = 0
        var microphone: Float = 0
        for _ in 0..<(seconds * 10) {
            try? await Task.sleep(for: .milliseconds(100))
            system = max(system, systemAudioPeak)
            microphone = max(microphone, microphonePeak)
        }
        if let failure = await engine.stopRecording() {
            throw NSError(domain: "RecordingState", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: failure])
        }
        return (system, microphone)
    }

    /// Stop the current recording and finalize the output file.
    func stopRecording(reason: StopReason = .requested) async {
        guard isRecording, !isStopping else { return }
        isStopping = true
        defer { isStopping = false }
        lastStop = (reason, Date())

        // Invalidate (stop) the timer and release it.
        elapsedTimer?.invalidate()
        elapsedTimer = nil

        if let failure = await recordingEngine?.stopRecording() {
            recordingError = recordingError ?? failure
            lastStop = (.writeError, lastStop?.at ?? Date())
        }

        // The archival WAV is complete at this point. Publish that fact before
        // starting the potentially long transcript drain.
        isRecording = false
        activeMicrophoneName = nil
        systemAudioLevel = 0
        microphoneLevel = 0
        systemAudioPeak = 0
        microphonePeak = 0
        duration = nil

        if sessionTranscriptionActive, let transcriptionRuntime {
            sessionTranscriptionActive = false
            let snapshot = await transcriptionRuntime.beginFinishingSession()
            updateTranscriptionStatus(snapshot)
        }
    }

    func updateStalledSources(_ sources: Set<TranscriptionSource>) {
        stalledSources = isRecording ? sources : []
    }

    /// The WAV can no longer be written: stop, keeping what is on disk, and say why.
    func recordingWriteFailed(_ message: String) async {
        recordingError = message
        await stopRecording(reason: .writeError)
    }

    /// Called by RecordingEngine to update audio levels for VU meters.
    /// Converts linear RMS values to normalized dB scale (0.0 to 1.0).
    func updateLevels(systemRMS: Float, systemPeak: Float, micRMS: Float, micPeak: Float) {
        // Convert linear amplitude to dB, then normalize to 0-1 range.
        // log10 gives us decibels: dB = 20 * log10(amplitude)
        // LevelMeter.minDB is -60, so silence maps to 0.0 and full scale to 1.0.
        systemAudioLevel = LevelMeter.dbToNormalized(systemRMS > 0 ? 20 * log10(systemRMS) : LevelMeter.minDB)
        systemAudioPeak = LevelMeter.dbToNormalized(systemPeak > 0 ? 20 * log10(systemPeak) : LevelMeter.minDB)
        microphoneLevel = LevelMeter.dbToNormalized(micRMS > 0 ? 20 * log10(micRMS) : LevelMeter.minDB)
        microphonePeak = LevelMeter.dbToNormalized(micPeak > 0 ? 20 * log10(micPeak) : LevelMeter.minDB)
    }

    var transcriptionDisplayState: TranscriptionRuntime.State {
        transcriptionConfigurationError == nil ? transcriptionSnapshot.state : .failed
    }

    var canStartRecording: Bool {
        !isRecording
            && !isStarting
            && !isStopping
            && !isTestingCapture
            && (!transcriptionEnabled || !canCancelTranscription)
    }

    var transcriptionError: String? {
        transcriptionConfigurationError ?? transcriptionSnapshot.error
    }

    func shutdownTranscription() async {
        await transcriptionRuntime?.shutdown()
    }

    /// Drops the untranscribed backlog of the current or draining session. A recording in
    /// progress continues without transcription.
    func cancelTranscription() async {
        guard let transcriptionRuntime else { return }
        sessionTranscriptionActive = false
        updateTranscriptionStatus(await transcriptionRuntime.cancelSession())
    }

    /// A session with transcription work still to do: live, lagging or draining.
    var canCancelTranscription: Bool {
        switch transcriptionSnapshot.state {
        case .active, .lagging, .reconnecting, .draining: return true
        default: return false
        }
    }

    // MARK: - Private Helpers

    private func updateElapsedTime() {
        guard let startTime = startTime else { return }
        elapsedTime = Date().timeIntervalSince(startTime)

        // Auto-stop if a duration limit was set.
        if let duration = duration, elapsedTime >= duration {
            Task {
                await stopRecording(reason: .duration)
            }
        }
    }

    private func transcriptionSettings() throws -> TranscriptionRuntime.Settings {
        let host = transcriptionHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = transcriptionLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            throw TranscriptionConfigurationError.missingHost
        }
        guard let serverURL = WhisperServerClient.serverURL(forHost: host) else {
            throw TranscriptionConfigurationError.invalidHost(host)
        }
        guard !language.isEmpty else {
            throw TranscriptionConfigurationError.missingLanguage
        }
        return .init(serverURL: serverURL, requestedLanguage: language)
    }

    /// Generate a filename like "recording_2024-01-15_14-30-45.wav"
    private func generateOutputPath() -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let timestamp = formatter.string(from: Date())
        return defaultOutputDirectory.appendingPathComponent("recording_\(timestamp).wav")
    }

    /// Format elapsed time as "MM:SS.T" for display in the UI.
    func formatElapsedTime() -> String {
        let minutes = Int(elapsedTime) / 60
        let seconds = Int(elapsedTime) % 60
        // truncatingRemainder is Swift's modulo for floating point.
        let tenths = Int((elapsedTime.truncatingRemainder(dividingBy: 1)) * 10)
        return String(format: "%02d:%02d.%d", minutes, seconds, tenths)
    }
}

private enum TranscriptionConfigurationError: Error, LocalizedError {
    case missingHost
    case invalidHost(String)
    case missingLanguage
    case sessionDraining

    var errorDescription: String? {
        switch self {
        case .missingHost:
            return "Enter the transcription host"
        case .invalidHost(let host):
            return "Transcription host must be a Tailscale IP (100.64.0.0/10), a *.ts.net name, localhost, or an https URL: \(host)"
        case .missingLanguage:
            return "Enter a language code or auto"
        case .sessionDraining:
            return "Previous transcript is still finishing"
        }
    }
}
