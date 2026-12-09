import Foundation
import Testing
@testable import SonoTwinApp

@Suite
struct SetupDiagnosisTests {
    private func inputs(
        bundlePath: String = "/Applications/SonoTwinApp.app",
        signatureError: String? = nil,
        microphone: PermissionManager.PermissionState = .authorized,
        screenRecording: PermissionManager.PermissionState = .authorized,
        settingsOpened: Bool = false,
        transcriptionEnabled: Bool = true,
        healthy: Bool? = true
    ) -> SetupDiagnosis.Inputs {
        SetupDiagnosis.Inputs(
            bundlePath: bundlePath,
            signatureError: signatureError,
            microphone: microphone,
            screenRecording: screenRecording,
            screenRecordingSettingsOpened: settingsOpened,
            transcriptionEnabled: transcriptionEnabled,
            transcriptionHost: "100.97.172.27",
            transcriptionHealthy: healthy,
            transcriptionError: healthy == false ? "connection refused" : nil
        )
    }

    @Test
    func everythingGrantedAndInstalledIsComplete() {
        #expect(SetupDiagnosis(inputs()).isComplete)
    }

    @Test
    func aBrokenSignatureFailsAndSaysToReinstall() throws {
        let step = try #require(SetupDiagnosis(inputs(signatureError: "invalid Info.plist")).step(.app))
        #expect(step.status == .failed)
        #expect(step.advice.joined().contains("make install"))
    }

    @Test
    func runningFromTheRepositoryNeedsAttention() throws {
        let diagnosis = SetupDiagnosis(inputs(bundlePath: "/Users/me/audioscribe/SonoTwinApp/SonoTwinApp.app"))
        #expect(try #require(diagnosis.step(.app)).status == .attention)
        #expect(!diagnosis.isComplete)
    }

    @Test
    func anUnaskedMicrophoneOffersTheSystemPrompt() throws {
        let step = try #require(SetupDiagnosis(inputs(microphone: .notDetermined)).step(.microphone))
        #expect(step.actions == [.requestMicrophone])
    }

    @Test
    func aBlockedMicrophoneOffersSettingsThenReset() throws {
        let step = try #require(SetupDiagnosis(inputs(microphone: .denied)).step(.microphone))
        #expect(step.status == .failed)
        #expect(step.actions == [.openMicrophoneSettings, .resetMicrophoneGrant])
    }

    /// The order the user follows: switch on in Settings, relaunch, and only then reset.
    @Test
    func deniedSystemAudioGivesSettingsRelaunchResetInOrder() throws {
        let step = try #require(
            SetupDiagnosis(inputs(screenRecording: .denied, settingsOpened: true)).step(.screenRecording)
        )
        #expect(step.status == .failed)
        #expect(step.actions == [.openScreenRecordingSettings, .relaunch, .resetScreenRecordingGrant])
        #expect(step.advice.count == 3)
        #expect(step.advice[1].contains("Relaunch"))
    }

    @Test
    func anUnreachableHostIsReportedButTranscriptionOffIsFine() throws {
        let down = try #require(SetupDiagnosis(inputs(healthy: false)).step(.transcription))
        #expect(down.status == .failed)
        #expect(down.summary.contains("connection refused"))
        #expect(SetupDiagnosis(inputs(transcriptionEnabled: false, healthy: nil)).isComplete)
        #expect(try #require(SetupDiagnosis(inputs(healthy: nil)).step(.transcription)).status == .attention)
    }

    @Test
    func theTestBundleSignatureIsReadable() {
        // Any bundle path must produce a verdict, never crash: a missing bundle is an error.
        #expect(AppIntegrity.signatureError(of: URL(fileURLWithPath: "/nonexistent.app")) != nil)
    }
}
