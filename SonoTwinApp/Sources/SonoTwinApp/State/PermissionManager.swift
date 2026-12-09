import AppKit
import AVFoundation
import CoreGraphics
import ScreenCaptureKit

struct ScreenRecordingPermissionProbe: Sendable {
    let preflight: @Sendable () -> Bool
    let request: @Sendable () -> Bool
    let verifyCaptureAccess: @Sendable () async throws -> Void

    static let live = ScreenRecordingPermissionProbe(
        preflight: { CGPreflightScreenCaptureAccess() },
        request: { CGRequestScreenCaptureAccess() },
        verifyCaptureAccess: {
            _ = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
        }
    )
}

@Observable
@MainActor
final class PermissionManager {
    enum PermissionState: String, Equatable, Codable {
        case unknown
        case notDetermined
        case authorized
        case denied
    }

    private(set) var microphonePermission: PermissionState = .unknown
    private(set) var screenRecordingPermission: PermissionState = .unknown
    private(set) var screenRecordingDiagnostic: String?
    private(set) var isRefreshingScreenRecording = false

    private let screenRecordingProbe: ScreenRecordingPermissionProbe

    init(screenRecordingProbe: ScreenRecordingPermissionProbe = .live) {
        self.screenRecordingProbe = screenRecordingProbe
        Task { @MainActor [weak self] in
            await self?.refreshPermissions()
        }
    }

    func refreshPermissions() async {
        refreshMicrophonePermission()
        guard !isRefreshingScreenRecording else { return }

        isRefreshingScreenRecording = true
        defer { isRefreshingScreenRecording = false }
        await refreshScreenRecordingPermission()
    }

    func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            microphonePermission = .authorized
            return true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            microphonePermission = granted ? .authorized : .denied
            return granted
        case .denied, .restricted:
            microphonePermission = .denied
            return false
        @unknown default:
            microphonePermission = .unknown
            return false
        }
    }

    func requestScreenRecordingPermission() async -> Bool {
        if !screenRecordingProbe.preflight() {
            _ = screenRecordingProbe.request()
        }
        await refreshScreenRecordingPermission()
        return screenRecordingPermission == .authorized
    }

    /// Re-reads the grants without ScreenCaptureKit, which can raise a macOS prompt; cheap
    /// enough to poll every second while the setup window is open. It only ever upgrades
    /// screen recording: preflight can stay false for a grant ScreenCaptureKit accepts, so a
    /// revoked grant shows at the next full `refreshPermissions`.
    func refreshQuietly() {
        refreshMicrophonePermission()
        if screenRecordingProbe.preflight() {
            screenRecordingPermission = .authorized
            screenRecordingDiagnostic = nil
        }
    }

    enum Grant: String {
        case microphone = "Microphone"
        case screenRecording = "ScreenCapture"
    }

    /// Forgets SonoTwin's decision for `grant`, so macOS asks again. Fixes a switch that is on
    /// in Settings but was stored for an older signature of the app.
    func resetGrant(_ grant: Grant) async throws {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.sonotwin.app"
        let status = try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = ["reset", grant.rawValue, bundleID]
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }.value
        guard status == 0 else {
            throw NSError(domain: "PermissionManager", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "tccutil reset \(grant.rawValue) failed"])
        }
        switch grant {
        case .microphone: microphonePermission = .notDetermined
        case .screenRecording: screenRecordingPermission = .denied
        }
    }

    func openSystemSettings(for permission: String) {
        let urlString: String
        switch permission {
        case "microphone":
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case "screenRecording":
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        default:
            urlString = "x-apple.systempreferences:com.apple.preference.security"
        }

        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    private func refreshMicrophonePermission() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            microphonePermission = .authorized
        case .denied, .restricted:
            microphonePermission = .denied
        case .notDetermined:
            microphonePermission = .notDetermined
        @unknown default:
            microphonePermission = .unknown
        }
    }

    private func refreshScreenRecordingPermission() async {
        if screenRecordingProbe.preflight() {
            screenRecordingPermission = .authorized
            screenRecordingDiagnostic = nil
            return
        }

        do {
            try await screenRecordingProbe.verifyCaptureAccess()
            screenRecordingPermission = .authorized
            screenRecordingDiagnostic = nil
        } catch {
            screenRecordingPermission = .denied
            screenRecordingDiagnostic = error.localizedDescription
        }
    }
}
