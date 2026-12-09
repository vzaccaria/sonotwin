import SwiftUI

/// The guided setup: one row per check, each with what to do and the buttons that do it.
/// Rows turn green by themselves: the model re-reads the state every second.
struct SetupView: View {
    @Bindable var model: SetupModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: model.isComplete ? "checkmark.seal.fill" : "wrench.and.screwdriver")
                    .foregroundStyle(model.isComplete ? .green : .orange)
                Text(model.isComplete ? "SonoTwin is ready" : "Set up SonoTwin")
                    .font(.title3.bold())
            }

            ForEach(model.diagnosis.steps, id: \.id) { step in
                SetupStepRow(step: step, busy: step.id == .transcription && model.isCheckingHost) {
                    model.perform($0)
                }
                Divider()
            }

            testSection

            if let error = model.actionError {
                Text(error).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button(model.isComplete ? "Done" : "Close", action: onClose)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .task { await model.checkEverything() }
        .onAppear { model.startPolling() }
        .onDisappear { model.stopPolling() }
    }

    private var testSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                statusDot(testColor)
                Text("Test recording").font(.headline)
                Spacer()
                if model.isTesting {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Record \(SetupModel.testSeconds) s") { Task { await model.runTest() } }
                        .disabled(!model.isComplete)
                }
            }
            Text(testText)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var testText: String {
        switch model.testResult {
        case nil:
            return model.isComplete
                ? "Play something (a video) and speak while it records; both sources must hear audio."
                : "Available once the steps above are green."
        case .passed?:
            return "Both microphone and system audio recorded sound."
        case .silent(let sources)?:
            let names = sources.map { $0 == .system ? "system audio (was something playing?)" : "microphone (did you speak? right input selected?)" }
            return "Only silence from " + names.joined(separator: " and ") + ". Try again."
        case .failed(let message)?:
            return "The test did not record: \(message)"
        }
    }

    private var testColor: Color {
        switch model.testResult {
        case .passed?: return .green
        case .silent?, .failed?: return .red
        case nil: return .gray
        }
    }
}

private struct SetupStepRow: View {
    let step: SetupDiagnosis.Step
    let busy: Bool
    let perform: (SetupDiagnosis.Action) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                statusDot(color)
                Text(title).font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
            }
            Text(step.summary)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(step.advice, id: \.self) { line in
                Text(line)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !step.actions.isEmpty {
                HStack {
                    ForEach(step.actions, id: \.self) { action in
                        Button(label(action)) { perform(action) }
                            .disabled(busy)
                    }
                }
            }
        }
    }

    private var title: String {
        switch step.id {
        case .app: return "App"
        case .microphone: return "Microphone"
        case .screenRecording: return "System audio"
        case .transcription: return "Transcription host"
        }
    }

    private var color: Color {
        switch step.status {
        case .ok: return .green
        case .attention: return .yellow
        case .failed: return .red
        }
    }

    private func label(_ action: SetupDiagnosis.Action) -> String {
        switch action {
        case .requestMicrophone, .requestScreenRecording: return "Allow"
        case .openMicrophoneSettings, .openScreenRecordingSettings: return "Open Settings"
        case .relaunch: return "Relaunch"
        case .resetMicrophoneGrant, .resetScreenRecordingGrant: return "Reset permission"
        case .checkTranscriptionHost: return "Check"
        }
    }
}

private func statusDot(_ color: Color) -> some View {
    Circle().fill(color).frame(width: 10, height: 10)
}
