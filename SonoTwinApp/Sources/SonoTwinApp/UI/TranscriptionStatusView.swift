import AppKit
import SwiftUI

// Live transcription mostly feeds agents through the socket, so the popover shows
// one status line (plus any error) and keeps every control under a collapsed Details.
struct TranscriptionStatusView: View {
    @Bindable var state: RecordingState
    @State private var showsDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text("Transcription: \(statusTitle)")
                    .font(.caption)
                    .fontWeight(.medium)
                Spacer()
                if state.transcriptionSnapshot.lagMilliseconds > 0 {
                    Text("lag \(formattedLag)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if let error = state.transcriptionError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            DisclosureGroup("Details", isExpanded: $showsDetails) {
                details
                    .padding(.top, 6)
            }
            .font(.caption)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle("Live transcription", isOn: $state.transcriptionEnabled)
                    .toggleStyle(.checkbox)
                    .disabled(state.isRecording)

                Spacer()

                if state.canCancelTranscription {
                    Button {
                        Task { await state.cancelTranscription() }
                    } label: {
                        Label("Cancel", systemImage: "xmark.circle")
                    }
                    .help("Drop the chunks not yet transcribed; the transcript keeps what is done")
                }

                Button {
                    Task { await state.checkTranscriptionServer() }
                } label: {
                    if state.transcriptionDisplayState == .checking {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Check", systemImage: "checkmark.circle")
                    }
                }
                .disabled(
                    state.isRecording
                        || state.canCancelTranscription
                        || state.transcriptionDisplayState == .checking
                )
                .help("Check that the transcription host answers")
            }

            Text(serverTitle)
                .font(.caption2)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 5) {
                Text("Spoken language")
                    .font(.caption)
                    .fontWeight(.medium)
                Picker("Spoken language", selection: $state.transcriptionLanguage) {
                    Text("Italian").tag("it")
                    Text("English").tag("en")
                    Text("Automatic").tag("auto")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            .disabled(state.isRecording)

            if state.transcriptionSnapshot.backlog > 0 || state.transcriptionSnapshot.lastCompletedSequence != nil {
                HStack(spacing: 12) {
                    Label(
                        "\(state.transcriptionSnapshot.backlog) pending",
                        systemImage: "tray.full"
                    )
                    if let sequence = state.transcriptionSnapshot.lastCompletedSequence {
                        Text("Last #\(sequence)")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            if let transcriptURL = state.transcriptionSnapshot.transcriptURL {
                CopyablePathRow(label: "Transcript", url: transcriptURL)
            }
            if let bundleURL = state.transcriptionSnapshot.bundleURL {
                CopyablePathRow(label: "Session", url: bundleURL)
            }

            HStack {
                Text("Host")
                    .fontWeight(.semibold)
                TextField("100.97.172.27:8178", text: $state.transcriptionHost)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1)
            }
            .font(.caption)
            .disabled(state.isRecording)
        }
    }

    private var statusTitle: String {
        switch state.transcriptionDisplayState {
        case .disabled: return "Disabled"
        case .idle: return state.transcriptionEnabled ? "Not checked" : "Disabled"
        case .checking: return "Checking server…"
        case .ready: return state.transcriptionEnabled ? "Ready" : "Server ready"
        case .active: return "Transcribing"
        case .lagging: return "Transcribing — lagging"
        case .reconnecting: return "Waiting for transcription host…"
        case .draining: return "Finishing transcript…"
        case .complete: return "Transcript complete"
        case .cancelled: return "Transcription cancelled"
        case .failed: return "Transcription failed"
        }
    }

    private var serverTitle: String {
        switch state.transcriptionSnapshot.serverState {
        case .idle: return "Server idle"
        case .starting: return "Server starting"
        case .ready: return "Server healthy"
        case .stopping: return "Server stopping"
        case .stopped: return "Server stopped"
        case .failed: return "Server failed"
        }
    }

    private var statusColor: Color {
        switch state.transcriptionDisplayState {
        case .ready, .active, .complete: return .green
        case .checking, .draining: return .blue
        case .lagging, .reconnecting: return .orange
        case .failed: return .red
        case .disabled, .idle, .cancelled: return .secondary
        }
    }

    private var formattedLag: String {
        String(format: "%.1fs", Double(state.transcriptionSnapshot.lagMilliseconds) / 1_000)
    }
}

struct CopyablePathRow: View {
    let label: String
    let url: URL

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(url.path)
                    .font(.system(.caption2, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(url.path)
                Spacer(minLength: 4)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.path, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.plain)
                .help("Copy path")

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.plain)
                .help("Show in Finder")
            }
        }
    }
}
