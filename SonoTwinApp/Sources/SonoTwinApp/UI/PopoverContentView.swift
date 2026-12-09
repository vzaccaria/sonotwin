import SwiftUI

// MARK: - PopoverContentView
// The main content view displayed in the menu bar popover.
// This is a "container view" that assembles other views into a complete UI.
//
// SwiftUI uses a declarative syntax - you describe what the UI should look like,
// and SwiftUI handles creating, updating, and animating the actual views.

struct PopoverContentView: View {

    // @Bindable connects to an @Observable object.
    // When any @Observable property changes, SwiftUI re-evaluates body.
    @Bindable var state: RecordingState
    let onOpenSetup: () -> Void

    var body: some View {
        // VStack stacks children vertically.
        // spacing: 16 puts 16 points between each child.
        VStack(spacing: 16) {

            // MARK: Header
            HStack {
                // SF Symbol icon - Apple's built-in icon library
                Image(systemName: "waveform")
                    .foregroundColor(.blue)
                Text("SonoTwin")
                    .font(.headline)
                Spacer()  // Pushes content to the left
            }

            Divider()  // Horizontal line separator

            // MARK: Setup
            // Shown only when a permission still needs attention; the setup window says what
            // to do.
            if !permissionsGranted {
                Button {
                    onOpenSetup()
                } label: {
                    Label("Permissions missing: open setup", systemImage: "exclamationmark.triangle.fill")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .tint(.orange)

                Divider()
            }

            // MARK: VU Meters
            // Real-time audio level meters.
            // These update ~30 times per second during recording.
            VStack(spacing: 12) {
                VUMeterView(
                    level: state.systemAudioLevel,
                    peak: state.systemAudioPeak,
                    label: "System Audio",
                    isEnabled: state.recordSystemAudio
                )

                VUMeterView(
                    level: state.microphoneLevel,
                    peak: state.microphonePeak,
                    label: "Microphone",
                    isEnabled: state.recordMicrophone
                )
            }

            Divider()

            // MARK: Recording Controls
            // Start/stop button and source toggles.
            // The closure is called when the button is tapped.
            RecordingControlsView(state: state) {
                // Task creates an async context for await calls.
                Task {
                    if state.isRecording {
                        await state.stopRecording()
                    } else {
                        do {
                            try await state.startRecording()
                        } catch {
                            // In production, you'd show an error alert here.
                            print("Recording error: \(error)")
                        }
                    }
                }
            }

            Divider()

            // MARK: Transcription
            TranscriptionStatusView(state: state)

            Divider()

            // MARK: Footer
            HStack {
                // Quit button terminates the app.
                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.link)  // Looks like a hyperlink
                .font(.caption)

                Spacer()

                Button("Setup…", action: onOpenSetup)
                    .buttonStyle(.link)
                    .font(.caption)

                Text("v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding()  // Add padding around all edges
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)  // Height follows the content
    }

    private var permissionsGranted: Bool {
        state.permissionManager.microphonePermission == .authorized
            && state.permissionManager.screenRecordingPermission == .authorized
    }
}
