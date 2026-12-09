import AppKit
import Foundation

/// Drives the guided setup: reads the live state into a `SetupDiagnosis`, applies the fixes
/// the user picks and runs the short test recording.
@MainActor
@Observable
final class SetupModel {
    enum TestResult: Equatable {
        case passed
        /// Sources that delivered only silence.
        case silent([TranscriptionSource])
        case failed(String)
    }

    private(set) var diagnosis: SetupDiagnosis
    private(set) var isCheckingHost = false
    private(set) var actionError: String?
    private(set) var isTesting = false
    private(set) var testResult: TestResult?

    private let state: RecordingState
    private var screenRecordingSettingsOpened = false
    private var transcriptionHealthy: Bool?
    private var pollTask: Task<Void, Never>?

    static let testSeconds = 5
    /// A peak below this is silence (meter scale 0...1).
    static let silencePeak: Float = 0.01

    init(state: RecordingState) {
        self.state = state
        diagnosis = SetupDiagnosis(Self.inputs(state: state, settingsOpened: false, healthy: nil))
    }

    var isComplete: Bool { diagnosis.isComplete }

    func refresh() {
        state.permissionManager.refreshQuietly()
        diagnosis = SetupDiagnosis(
            Self.inputs(state: state, settingsOpened: screenRecordingSettingsOpened, healthy: transcriptionHealthy)
        )
    }

    /// Full check, including the transcription host; run when the window opens.
    func checkEverything() async {
        await state.permissionManager.refreshPermissions()
        await checkHost()
    }

    /// Re-reads the state every second until `stopPolling`.
    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func perform(_ action: SetupDiagnosis.Action) {
        actionError = nil
        let permissions = state.permissionManager
        switch action {
        case .requestMicrophone:
            Task { _ = await permissions.requestMicrophonePermission(); refresh() }
        case .openMicrophoneSettings:
            permissions.openSystemSettings(for: "microphone")
        case .requestScreenRecording, .openScreenRecordingSettings:
            // Asking first puts SonoTwinApp in the Settings list, so the user has a switch to
            // turn on; then show the pane in case macOS did not.
            _ = CGRequestScreenCaptureAccess()
            permissions.openSystemSettings(for: "screenRecording")
            screenRecordingSettingsOpened = true
        case .relaunch:
            relaunch()
        case .resetMicrophoneGrant:
            reset(.microphone)
        case .resetScreenRecordingGrant:
            reset(.screenRecording)
        case .checkTranscriptionHost:
            Task { await checkHost() }
        }
        refresh()
    }

    /// Records `testSeconds` of both sources to a temporary file, audio only, and reports the
    /// sources that stayed silent. The recording settings are restored afterwards.
    func runTest() async {
        guard state.canStartRecording, !isTesting else {
            testResult = .failed("SonoTwin is busy: stop the current recording first.")
            return
        }
        isTesting = true
        testResult = nil
        defer { isTesting = false }

        let saved = (state.recordSystemAudio, state.recordMicrophone, state.transcriptionEnabled, state.duration)
        defer {
            state.recordSystemAudio = saved.0
            state.recordMicrophone = saved.1
            state.transcriptionEnabled = saved.2
            state.duration = saved.3
        }
        state.recordSystemAudio = true
        state.recordMicrophone = true
        state.transcriptionEnabled = false
        state.duration = TimeInterval(Self.testSeconds)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonotwin-setup-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try await state.startRecording(outputPath: url)
        } catch {
            testResult = .failed(error.localizedDescription)
            return
        }

        var systemPeak: Float = 0
        var microphonePeak: Float = 0
        while state.isRecording {
            systemPeak = max(systemPeak, state.systemAudioPeak)
            microphonePeak = max(microphonePeak, state.microphonePeak)
            try? await Task.sleep(for: .milliseconds(100))
        }
        if let error = state.recordingError {
            testResult = .failed(error)
            return
        }
        var silent: [TranscriptionSource] = []
        if systemPeak < Self.silencePeak { silent.append(.system) }
        if microphonePeak < Self.silencePeak { silent.append(.microphone) }
        testResult = silent.isEmpty ? .passed : .silent(silent)
    }

    private func checkHost() async {
        guard state.transcriptionEnabled else {
            refresh()
            return
        }
        isCheckingHost = true
        defer { isCheckingHost = false }
        await state.checkTranscriptionServer()
        transcriptionHealthy = state.transcriptionSnapshot.serverHealthy
        refresh()
    }

    private func reset(_ grant: PermissionManager.Grant) {
        do {
            try state.permissionManager.resetGrant(grant)
            screenRecordingSettingsOpened = false
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// Reopens SonoTwin so macOS applies a screen recording grant. Refused while recording.
    private func relaunch() {
        guard !state.isRecording, !state.isStarting else {
            actionError = "Stop the recording before relaunching."
            return
        }
        let bundlePath = Bundle.main.bundleURL.path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Wait for this instance to exit, then open the bundle again.
        process.arguments = ["-c", "while /bin/kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"", bundlePath]
        do {
            try process.run()
        } catch {
            actionError = error.localizedDescription
            return
        }
        NSApp.terminate(nil)
    }

    /// The setup checks as `sonotwin-ctl doctor` sees them: full permission check and, unless
    /// SonoTwin is busy, a transcription host check.
    static func diagnose(state: RecordingState) async -> SetupDiagnosis {
        await state.permissionManager.refreshPermissions()
        var healthy: Bool?
        if state.transcriptionEnabled, !state.isRecording, !state.canCancelTranscription {
            await state.checkTranscriptionServer()
            healthy = state.transcriptionSnapshot.serverHealthy
        }
        return SetupDiagnosis(inputs(state: state, settingsOpened: false, healthy: healthy))
    }

    private static func inputs(state: RecordingState, settingsOpened: Bool, healthy: Bool?) -> SetupDiagnosis.Inputs {
        SetupDiagnosis.Inputs(
            bundlePath: AppIntegrity.bundlePath,
            signatureError: AppIntegrity.signatureError(),
            microphone: state.permissionManager.microphonePermission,
            screenRecording: state.permissionManager.screenRecordingPermission,
            screenRecordingSettingsOpened: settingsOpened,
            transcriptionEnabled: state.transcriptionEnabled,
            transcriptionHost: state.transcriptionHost,
            transcriptionHealthy: healthy,
            transcriptionError: healthy == false ? state.transcriptionError : nil
        )
    }
}
