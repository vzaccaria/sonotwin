import Foundation
import Security

/// What the guided setup checks, and for each check what the user has to do next. Pure: the
/// live probes fill `Inputs`, so the wording and the order of the advice are testable.
struct SetupDiagnosis: Codable, Equatable {
    enum StepID: String, Codable, CaseIterable {
        case app
        case microphone
        case screenRecording
        case transcription
    }

    enum Status: String, Codable {
        case ok
        case attention
        case failed
    }

    /// Fixes the setup window can apply for a step.
    enum Action: String, Codable {
        case requestMicrophone
        case openMicrophoneSettings
        case requestScreenRecording
        case openScreenRecordingSettings
        case relaunch
        case resetMicrophoneGrant
        case resetScreenRecordingGrant
        case checkTranscriptionHost
    }

    struct Step: Codable, Equatable {
        let id: StepID
        let status: Status
        let summary: String
        /// What to do, in order; empty when the step is fine.
        let advice: [String]
        let actions: [Action]
    }

    struct Inputs: Equatable {
        var bundlePath: String
        var signatureError: String?
        var microphone: PermissionManager.PermissionState
        var screenRecording: PermissionManager.PermissionState
        /// The user already opened the screen recording pane from the setup in this run.
        var screenRecordingSettingsOpened: Bool
        var transcriptionEnabled: Bool
        var transcriptionHost: String
        /// nil until the host was checked.
        var transcriptionHealthy: Bool?
        var transcriptionError: String?
    }

    let steps: [Step]

    var isComplete: Bool { steps.allSatisfy { $0.status == .ok } }

    func step(_ id: StepID) -> Step? { steps.first { $0.id == id } }

    static let installDirectory = "/Applications/"

    init(_ inputs: Inputs) {
        steps = [
            Self.appStep(inputs),
            Self.microphoneStep(inputs.microphone),
            Self.screenRecordingStep(inputs),
            Self.transcriptionStep(inputs)
        ]
    }

    private static func appStep(_ inputs: Inputs) -> Step {
        if let error = inputs.signatureError {
            return Step(
                id: .app,
                status: .failed,
                summary: "The app's signature is broken (\(error)); macOS ignores its permissions.",
                advice: ["Reinstall it: run `make install` in the SonoTwin repository, then reopen it."],
                actions: []
            )
        }
        if !inputs.bundlePath.hasPrefix(installDirectory) {
            return Step(
                id: .app,
                status: .attention,
                summary: "Running from \(inputs.bundlePath), not from /Applications.",
                advice: ["Run `make install` and use /Applications/SonoTwinApp.app for meetings."],
                actions: []
            )
        }
        return Step(id: .app, status: .ok, summary: "Installed in /Applications, signature valid.",
                    advice: [], actions: [])
    }

    private static func microphoneStep(_ state: PermissionManager.PermissionState) -> Step {
        switch state {
        case .authorized:
            return Step(id: .microphone, status: .ok, summary: "Microphone allowed.", advice: [], actions: [])
        case .notDetermined, .unknown:
            return Step(
                id: .microphone,
                status: .attention,
                summary: "SonoTwin has not asked for the microphone yet.",
                advice: ["Click Allow, then choose Allow in the macOS dialog."],
                actions: [.requestMicrophone]
            )
        case .denied:
            return Step(
                id: .microphone,
                status: .failed,
                summary: "Microphone blocked.",
                advice: [
                    "Open Settings and switch on SonoTwinApp under Microphone; this step turns green by itself.",
                    "Already on but still red? Reset the permission, then click Allow again."
                ],
                actions: [.openMicrophoneSettings, .resetMicrophoneGrant]
            )
        }
    }

    private static func screenRecordingStep(_ inputs: Inputs) -> Step {
        let neverAsked = inputs.screenRecording == .notDetermined || inputs.screenRecording == .unknown
        switch inputs.screenRecording {
        case .authorized:
            return Step(id: .screenRecording, status: .ok, summary: "System audio allowed.",
                        advice: [], actions: [])
        case _ where neverAsked && !inputs.screenRecordingSettingsOpened:
            return Step(
                id: .screenRecording,
                status: .attention,
                summary: "System audio (Screen & System Audio Recording) not allowed yet.",
                advice: [
                    "Click Allow: macOS opens Settings. Switch on SonoTwinApp and confirm with Touch ID or your password.",
                    "If macOS offers Quit & Reopen, choose Later and use Relaunch here."
                ],
                actions: [.requestScreenRecording, .openScreenRecordingSettings]
            )
        default:
            // macOS applies this grant to a running app only after a relaunch, so the order is:
            // switch on, relaunch, and only then suspect a grant left by an older signature.
            return Step(
                id: .screenRecording,
                status: .failed,
                summary: "System audio not allowed.",
                advice: [
                    "1. In Settings > Privacy & Security > Screen & System Audio Recording, switch on SonoTwinApp.",
                    "2. Then click Relaunch: macOS applies this permission only to a reopened app.",
                    "3. Still red after the relaunch with the switch on? Click Reset permission and start again from 1."
                ],
                actions: [.openScreenRecordingSettings, .relaunch, .resetScreenRecordingGrant]
            )
        }
    }

    private static func transcriptionStep(_ inputs: Inputs) -> Step {
        guard inputs.transcriptionEnabled else {
            return Step(id: .transcription, status: .ok,
                        summary: "Live transcription off: recordings are audio only.", advice: [], actions: [])
        }
        let host = inputs.transcriptionHost.isEmpty ? "no host set" : inputs.transcriptionHost
        switch inputs.transcriptionHealthy {
        case true?:
            return Step(id: .transcription, status: .ok, summary: "Transcription host \(host) answers.",
                        advice: [], actions: [.checkTranscriptionHost])
        case false?:
            return Step(
                id: .transcription,
                status: .failed,
                summary: "Transcription host \(host) does not answer\(inputs.transcriptionError.map { ": \($0)" } ?? ".")",
                advice: [
                    "Check that the Mac mini is on and on Tailscale, and that the host is its 100.x address or *.ts.net name.",
                    "Recordings still work without it; the transcript is made afterwards."
                ],
                actions: [.checkTranscriptionHost]
            )
        case nil:
            return Step(id: .transcription, status: .attention,
                        summary: "Transcription host \(host) not checked yet.",
                        advice: ["Click Check."], actions: [.checkTranscriptionHost])
        }
    }
}

/// Where the running app lives and whether its signature still holds.
enum AppIntegrity {
    static var bundlePath: String { Bundle.main.bundleURL.path }

    /// nil when the bundle's signature is valid; otherwise why not.
    static func signatureError(of bundleURL: URL = Bundle.main.bundleURL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &code) == errSecSuccess,
              let code else {
            return "cannot read the signature"
        }
        let status = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil)
        guard status != errSecSuccess else { return nil }
        return (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
    }
}
