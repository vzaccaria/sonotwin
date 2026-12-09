import AppKit
import Foundation

/// Drives the guided setup: reads the live state into a `SetupDiagnosis`, applies the fixes
/// the user picks and runs the short capture test.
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
    /// The last host check and the host it was for: a different host is unchecked.
    private var hostCheck: (host: String, healthy: Bool, error: String?)?
    private var signatureError: String?
    private var pollTask: Task<Void, Never>?

    static let testSeconds = 5
    /// A peak below this (about -36 dBFS on the meter's -60...0 dB scale) is room noise, not
    /// speech or playback.
    static let silencePeak: Float = 0.4

    init(state: RecordingState) {
        self.state = state
        let signatureError = AppIntegrity.signatureError()
        self.signatureError = signatureError
        diagnosis = SetupDiagnosis(Self.inputs(state: state, signatureError: signatureError, hostCheck: nil))
    }

    var isComplete: Bool { diagnosis.isComplete }

    /// The capture test needs only the two grants and a sound app, not the transcription host.
    var canTest: Bool {
        diagnosis.step(.microphone)?.status == .ok
            && diagnosis.step(.screenRecording)?.status == .ok
            && diagnosis.step(.app)?.status != .failed
            && state.canStartRecording
    }

    func refresh() {
        state.permissionManager.refreshQuietly()
        diagnosis = SetupDiagnosis(Self.inputs(state: state, signatureError: signatureError, hostCheck: hostCheck))
    }

    /// Full check, including ScreenCaptureKit, the signature and the transcription host; run
    /// when the window opens.
    func checkEverything() async {
        signatureError = AppIntegrity.signatureError()
        await state.permissionManager.refreshPermissions()
        await checkHost()
    }

    /// Re-reads the state every second until `stopPolling`; the window's owner calls both.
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
        case .openScreenRecordingSettings:
            // Asking first puts SonoTwinApp in the Settings list, so the user has a switch to
            // turn on; then show the pane in case macOS did not.
            _ = CGRequestScreenCaptureAccess()
            permissions.openSystemSettings(for: "screenRecording")
        case .relaunch:
            relaunch()
        case .resetMicrophoneGrant:
            Task { await reset(.microphone) }
        case .resetScreenRecordingGrant:
            Task { await reset(.screenRecording) }
        case .checkTranscriptionHost:
            Task { await checkHost() }
        }
        refresh()
    }

    func runTest() async {
        guard !isTesting else { return }
        isTesting = true
        testResult = nil
        defer { isTesting = false }
        do {
            let peaks = try await state.runCaptureTest(seconds: Self.testSeconds)
            var silent: [TranscriptionSource] = []
            if peaks.system < Self.silencePeak { silent.append(.system) }
            if peaks.microphone < Self.silencePeak { silent.append(.microphone) }
            testResult = silent.isEmpty ? .passed : .silent(silent)
        } catch {
            testResult = .failed(error.localizedDescription)
        }
    }

    private func checkHost() async {
        defer { refresh() }
        guard state.transcriptionEnabled else { return }
        isCheckingHost = true
        defer { isCheckingHost = false }
        hostCheck = await Self.hostCheck(state: state)
    }

    /// Checks the configured host now, or reports the live session's health while SonoTwin
    /// is recording or finishing a transcript (it then must not reconfigure the client).
    private static func hostCheck(state: RecordingState) async -> (host: String, healthy: Bool, error: String?) {
        let host = state.transcriptionHost
        if !state.isRecording, !state.canCancelTranscription {
            await state.checkTranscriptionServer()
        }
        let healthy = state.transcriptionConfigurationError == nil && state.transcriptionSnapshot.serverHealthy
        return (host, healthy, healthy ? nil : state.transcriptionError)
    }

    private func reset(_ grant: PermissionManager.Grant) async {
        guard !state.isRecording, !state.isTestingCapture else {
            actionError = "Stop the recording before resetting a permission."
            return
        }
        do {
            try await state.permissionManager.resetGrant(grant)
        } catch {
            actionError = error.localizedDescription
        }
        refresh()
    }

    /// Reopens SonoTwin so macOS applies a screen recording grant. Refused while recording.
    private func relaunch() {
        guard !state.isRecording, !state.isStarting, !state.isTestingCapture else {
            actionError = "Stop the recording before relaunching."
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Wait for this instance to exit, then open the bundle again; the path is `$0`, never
        // part of the script.
        process.arguments = [
            "-c",
            "while /bin/kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"",
            Bundle.main.bundleURL.path
        ]
        do {
            try process.run()
        } catch {
            actionError = error.localizedDescription
            return
        }
        NSApp.terminate(nil)
    }

    /// The setup checks as `sonotwin-ctl doctor` sees them.
    static func diagnose(state: RecordingState) async -> SetupDiagnosis {
        await state.permissionManager.refreshPermissions()
        let check = state.transcriptionEnabled ? await hostCheck(state: state) : nil
        return SetupDiagnosis(inputs(state: state, signatureError: AppIntegrity.signatureError(), hostCheck: check))
    }

    private static func inputs(
        state: RecordingState,
        signatureError: String?,
        hostCheck: (host: String, healthy: Bool, error: String?)?
    ) -> SetupDiagnosis.Inputs {
        let current = hostCheck?.host == state.transcriptionHost ? hostCheck : nil
        return SetupDiagnosis.Inputs(
            bundlePath: AppIntegrity.bundlePath,
            signatureError: signatureError,
            microphone: state.permissionManager.microphonePermission,
            screenRecording: state.permissionManager.screenRecordingPermission,
            transcriptionEnabled: state.transcriptionEnabled,
            transcriptionHost: state.transcriptionHost,
            transcriptionHealthy: current?.healthy,
            transcriptionError: current?.error
        )
    }
}
